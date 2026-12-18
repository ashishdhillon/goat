package si.goat.mobile

import android.app.Application
import android.os.Build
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
import si.goat.mobile.core.FfiMetricsProvider
import si.goat.mobile.core.GoatCoreClient
import si.goat.mobile.core.LiveGoatCoreClient
import si.goat.mobile.core.NativeClientRuntimeConfig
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
    private val liveClientInitStarted = AtomicBoolean(false)

    private val _cutoverMigrationState = MutableStateFlow<CutoverMigrationState>(
        CutoverMigrationState.Pending,
    )
    val cutoverMigrationState: StateFlow<CutoverMigrationState> =
        _cutoverMigrationState.asStateFlow()

    @Volatile
    private var liveCoreClient: LiveGoatCoreClient? = null

    private val unboundCoreClient: UnboundGoatCoreClient by lazy {
        UnboundGoatCoreClient(penChannel = PenChannel.fromBuildConfig())
    }

    /**
     * All app-level core operations pass through [CutoverGatedGoatCoreClient] (matching iOS SSOT
     * `CutoverGatedGoatCoreClient.swift`) so legacy credential migration settles before host reads.
     *
     * SQLite opening (`conversations.sqlite` + `shell-store.sqlite` inside `no_backup/goat-conversation-cache`)
     * runs strictly off the main thread AFTER cutover settles (`maybeAttachLiveRuntimePostCutover`),
     * never blocking [MainActivity.onCreate] or racing pre-cutover storage reads.
     */
    val coreClient: GoatCoreClient by lazy {
        CutoverGatedGoatCoreClient(
            underlyingProvider = { liveCoreClient ?: unboundCoreClient },
            cutoverStateFlow = cutoverMigrationState,
            awaitCutoverSettlement = { awaitCutoverMigration() },
        )
    }

    /**
     * Non-blocking FFI metrics provider that reads live counters ONLY once the post-cutover
     * background initializer has opened [LiveGoatCoreClient] — never triggers SQLite open on Main Thread.
     */
    val ffiMetricsProvider: FfiMetricsProvider = object : FfiMetricsProvider {
        override fun currentFfiMetrics(): FfiBoundaryMetricsSnapshot? =
            liveCoreClient?.currentFfiMetrics()
    }

    override fun onCreate() {
        super.onCreate()
        lifecycleDriver.attach(this)
        scheduleLegacySecureStoreMigration()
    }

    private fun maybeAttachLiveRuntimePostCutover() {
        val state = _cutoverMigrationState.value
        if (state !is CutoverMigrationState.NoLegacyData && state !is CutoverMigrationState.Completed) {
            return
        }
        if (!UniFFINativeClientBridge.isAvailable()) return
        if (!liveClientInitStarted.compareAndSet(false, true)) return

        val channel = PenChannel.fromBuildConfig()
        // Matches backup_rules.xml (`root:no_backup/goat-conversation-cache`) & RN cutover path.
        val cacheDir = File(noBackupFilesDir, CONVERSATION_CACHE_DIR_NAME).apply { mkdirs() }
        val config = NativeClientRuntimeConfig(
            conversationDbPath = File(cacheDir, "conversations.sqlite").absolutePath,
            shellDbPath = File(cacheDir, "shell-store.sqlite").absolutePath,
            deviceId = "android-${BuildConfig.APPLICATION_ID}",
            deviceName = Build.MODEL?.takeIf { it.isNotBlank() } ?: "Android",
            penChannel = channel.wireName,
        )
        val bridge = UniFFINativeClientBridge.tryOpen(config).getOrNull() ?: return
        val live = LiveGoatCoreClient(
            bridge = bridge,
            penChannel = channel,
            scope = appScope,
        )
        liveCoreClient = live
        lifecycleDriver.registerLifecycleParticipant(live)
        lifecycleDriver.registerMemoryParticipant(live)
    }

    suspend fun awaitCutoverMigration(): CutoverMigrationState =
        cutoverMigrationState.first { state ->
            state !is CutoverMigrationState.Pending && state !is CutoverMigrationState.Running
        }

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
                val legacyPrefs = getSharedPreferences(
                    LegacyExpoSecureStoreMigrator.LEGACY_PREFS_NAME,
                    MODE_PRIVATE,
                )
                if (legacyPrefs.all.isEmpty()) {
                    _cutoverMigrationState.value = CutoverMigrationState.NoLegacyData
                    maybeAttachLiveRuntimePostCutover()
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
                maybeAttachLiveRuntimePostCutover()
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

    companion object {
        const val CONVERSATION_CACHE_DIR_NAME = "goat-conversation-cache"
    }
}
