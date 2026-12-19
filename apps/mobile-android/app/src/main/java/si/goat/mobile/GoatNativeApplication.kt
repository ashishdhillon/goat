package si.goat.mobile

import android.app.Application
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import si.goat.mobile.core.CutoverGatedGoatCoreClient
import si.goat.mobile.core.FfiBoundaryMetricsSnapshot
import si.goat.mobile.core.GoatCoreClient
import si.goat.mobile.core.LiveGoatCoreClient
import si.goat.mobile.core.NativeClientBridge
import si.goat.mobile.core.PenChannel
import si.goat.mobile.core.UnboundGoatCoreClient
import si.goat.mobile.core.UniFFINativeClientBridge
import si.goat.mobile.cutover.AndroidEncryptedSecretStore
import si.goat.mobile.cutover.AndroidKeyStoreLookup
import si.goat.mobile.cutover.KeyStoreLookup
import si.goat.mobile.cutover.LegacyExpoSecureStoreMigrator
import si.goat.mobile.cutover.MigrationReport
import si.goat.mobile.cutover.SecureSecretStore
import si.goat.mobile.lifecycle.GoatAndroidLifecycleDriver
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Explicit, sanitized startup migration outcome observed by core startup (`M1-A` / `M1-INT`)
 * and diagnostics so cutover failures are never silently conflated with "no legacy data".
 */
sealed interface CutoverMigrationState {
    data object Pending : CutoverMigrationState

    data object Running : CutoverMigrationState

    data object NoLegacyData : CutoverMigrationState

    data class Completed(val report: MigrationReport) : CutoverMigrationState

    /**
     * Non-throwing migration finished with one or more failed/unmigrated keys or an unpersisted
     * completion marker (`report.isCleanSuccess == false`).
     */
    data class Incomplete(
        val report: MigrationReport,
        val retryable: Boolean = true,
    ) : CutoverMigrationState

    data class Failed(
        /** Sanitized error category (never includes secret material or raw payloads). */
        val errorCategory: String,
        val retryable: Boolean = true,
    ) : CutoverMigrationState
}

class GoatNativeApplication : Application() {
    val lifecycleDriver: GoatAndroidLifecycleDriver = GoatAndroidLifecycleDriver()

    private val appScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val migrationRunning = AtomicBoolean(false)
    private val liveClientLock = Any()

    @Volatile
    private var liveCoreClient: LiveGoatCoreClient? = null

    private val fallbackUnboundClient: UnboundGoatCoreClient by lazy {
        UnboundGoatCoreClient(penChannel = PenChannel.fromBuildConfig())
    }

    /**
     * Active core client bound by the application.
     *
     * - When `M1-INT` UniFFI bindings (`expo.modules.goatpenrs.core.NativeClientHandle`) are linked
     *   into the APK, returns a fail-closed [CutoverGatedGoatCoreClient] that opens [LiveGoatCoreClient]
     *   strictly post-cutover off the main thread inside `noBackupFilesDir/goat-conversation-cache`.
     * - In pure JVM/Robolectric builds without `.so` / UniFFI bindings, returns [UnboundGoatCoreClient]
     *   honestly with zero fabricated data.
     */
    val coreClient: GoatCoreClient by lazy {
        if (UniFFINativeClientBridge.isAvailable()) {
            CutoverGatedGoatCoreClient(
                penChannel = PenChannel.fromBuildConfig(),
                cutoverState = cutoverMigrationState,
                underlyingProvider = { resolveOrOpenLiveCoreClient() ?: fallbackUnboundClient },
                scope = appScope,
            )
        } else {
            fallbackUnboundClient
        }
    }

    private val _cutoverMigrationState = MutableStateFlow<CutoverMigrationState>(
        CutoverMigrationState.Pending,
    )
    val cutoverMigrationState: StateFlow<CutoverMigrationState> =
        _cutoverMigrationState.asStateFlow()

    override fun onCreate() {
        super.onCreate()
        lifecycleDriver.attach(this)
        scheduleLegacySecureStoreMigration()
    }

    /** Exposes live lock-free Rust `FfiBoundaryMetrics` for Diagnostics (`M4-C`). */
    fun ffiMetricsSnapshot(): FfiBoundaryMetricsSnapshot =
        liveCoreClient?.ffiMetricsSnapshot() ?: FfiBoundaryMetricsSnapshot()

    /**
     * Suspends until startup cutover migration settles to a terminal state
     * (`NoLegacyData`, `Completed`, or `Failed`), gating future `M1-A`/`M1-INT` secret reads.
     */
    suspend fun awaitCutoverMigration(): CutoverMigrationState =
        cutoverMigrationState.first { state ->
            state !is CutoverMigrationState.Pending && state !is CutoverMigrationState.Running
        }

    /**
     * Runs one-time idempotent cutover migration from `expo-secure-store` (`SecureStore.xml`) into
     * `EncryptedSharedPreferences` strictly off the main thread, publishing an explicit sanitized
     * [CutoverMigrationState] with retry support.
     */
    fun retryLegacySecureStoreMigration(
        dispatcher: CoroutineDispatcher = Dispatchers.IO,
        secretStoreFactory: () -> SecureSecretStore = { AndroidEncryptedSecretStore.open(this) },
        keyStoreLookup: KeyStoreLookup = AndroidKeyStoreLookup(),
    ) {
        scheduleLegacySecureStoreMigration(
            dispatcher = dispatcher,
            secretStoreFactory = secretStoreFactory,
            keyStoreLookup = keyStoreLookup,
        )
    }

    internal fun scheduleLegacySecureStoreMigration(
        dispatcher: CoroutineDispatcher = Dispatchers.IO,
        secretStoreFactory: () -> SecureSecretStore = { AndroidEncryptedSecretStore.open(this) },
        keyStoreLookup: KeyStoreLookup = AndroidKeyStoreLookup(),
    ) {
        if (!migrationRunning.compareAndSet(false, true)) return
        _cutoverMigrationState.value = CutoverMigrationState.Running

        appScope.launch(dispatcher) {
            try {
                // All SharedPreferences and KeyStore disk IO runs strictly off the main thread.
                val legacyPrefs = getSharedPreferences(
                    LegacyExpoSecureStoreMigrator.LEGACY_PREFS_NAME,
                    MODE_PRIVATE,
                )
                if (legacyPrefs.all.isEmpty()) {
                    _cutoverMigrationState.value = CutoverMigrationState.NoLegacyData
                    warmLiveCoreClientOffMainThread()
                    return@launch
                }

                val targetStore = secretStoreFactory()
                val migrator = LegacyExpoSecureStoreMigrator(
                    legacyPrefs = legacyPrefs,
                    targetStore = targetStore,
                    keyStore = keyStoreLookup,
                )
                val report = migrator.migrateIfNeeded()
                _cutoverMigrationState.value = if (report.isCleanSuccess) {
                    CutoverMigrationState.Completed(report)
                } else {
                    CutoverMigrationState.Incomplete(report = report, retryable = true)
                }
                if (report.isCleanSuccess) {
                    warmLiveCoreClientOffMainThread()
                }
            } catch (error: Throwable) {
                val category = error::class.simpleName ?: "CutoverMigrationException"
                _cutoverMigrationState.value = CutoverMigrationState.Failed(
                    errorCategory = category,
                    retryable = true,
                )
            } finally {
                migrationRunning.set(false)
            }
        }
    }

    internal fun createCutoverGatedClientForBridge(
        bridgeFactory: () -> NativeClientBridge,
        secretStore: SecureSecretStore? = null,
        ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    ): CutoverGatedGoatCoreClient {
        val channel = PenChannel.fromBuildConfig()
        return CutoverGatedGoatCoreClient(
            penChannel = channel,
            cutoverState = cutoverMigrationState,
            underlyingProvider = {
                val client = LiveGoatCoreClient(
                    penChannel = channel,
                    bridge = bridgeFactory(),
                    secretStore = secretStore,
                    ioDispatcher = ioDispatcher,
                )
                lifecycleDriver.registerLifecycleParticipant(client)
                lifecycleDriver.registerMemoryParticipant(client)
                liveCoreClient = client
                client
            },
            scope = appScope,
        )
    }

    private fun warmLiveCoreClientOffMainThread() {
        if (!UniFFINativeClientBridge.isAvailable()) return
        appScope.launch(Dispatchers.IO) {
            resolveOrOpenLiveCoreClient()
        }
    }

    private fun resolveOrOpenLiveCoreClient(): LiveGoatCoreClient? {
        liveCoreClient?.let { return it }
        if (!UniFFINativeClientBridge.isAvailable()) return null
        return synchronized(liveClientLock) {
            liveCoreClient?.let { return@synchronized it }
            runCatching {
                // Uses `no_backup/goat-conversation-cache` matching `backup_rules.xml` & RN cutover.
                val cacheDir = File(noBackupFilesDir, CONVERSATION_CACHE_DIR_NAME).apply { mkdirs() }
                val conversationsDbPath = File(cacheDir, "conversations.sqlite").absolutePath
                val shellStorePath = File(cacheDir, "shell-store.sqlite").absolutePath
                val channel = PenChannel.fromBuildConfig()
                val bridge = UniFFINativeClientBridge.open(
                    conversationsDbPath = conversationsDbPath,
                    shellStorePath = shellStorePath,
                    penChannel = channel,
                )
                val secretStore = runCatching { AndroidEncryptedSecretStore.open(this) }.getOrNull()
                val client = LiveGoatCoreClient(
                    penChannel = channel,
                    bridge = bridge,
                    secretStore = secretStore,
                    ioDispatcher = Dispatchers.IO,
                )
                lifecycleDriver.registerLifecycleParticipant(client)
                lifecycleDriver.registerMemoryParticipant(client)
                liveCoreClient = client
                client
            }.getOrNull()
        }
    }

    companion object {
        const val CONVERSATION_CACHE_DIR_NAME: String = "goat-conversation-cache"
    }
}
