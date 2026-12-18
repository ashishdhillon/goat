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

    private val _cutoverMigrationState = MutableStateFlow<CutoverMigrationState>(
        CutoverMigrationState.Pending,
    )
    val cutoverMigrationState: StateFlow<CutoverMigrationState> =
        _cutoverMigrationState.asStateFlow()

    private val rawCoreClient: GoatCoreClient by lazy {
        val channel = PenChannel.fromBuildConfig()
        val liveClient = createLiveClientIfAvailable(channel)
        if (liveClient != null) {
            lifecycleDriver.registerLifecycleParticipant(liveClient)
            lifecycleDriver.registerMemoryParticipant(liveClient)
            liveClient
        } else {
            UnboundGoatCoreClient(penChannel = channel)
        }
    }

    /**
     * All app-level core operations pass through [CutoverGatedGoatCoreClient] (matching iOS SSOT
     * `CutoverGatedGoatCoreClient.swift`) so legacy credential migration settles before host reads.
     */
    val coreClient: GoatCoreClient by lazy {
        CutoverGatedGoatCoreClient(
            underlying = rawCoreClient,
            cutoverStateFlow = cutoverMigrationState,
            awaitCutoverSettlement = { awaitCutoverMigration() },
        )
    }

    val ffiMetricsProvider: FfiMetricsProvider?
        get() = rawCoreClient as? FfiMetricsProvider

    override fun onCreate() {
        super.onCreate()
        lifecycleDriver.attach(this)
        scheduleLegacySecureStoreMigration()
    }

    private fun createLiveClientIfAvailable(channel: PenChannel): LiveGoatCoreClient? {
        if (!UniFFINativeClientBridge.isAvailable()) return null
        val cacheDir = File(noBackupFilesDir, "goat2-native-cache").apply { mkdirs() }
        val config = NativeClientRuntimeConfig(
            conversationDbPath = File(cacheDir, "conversations.sqlite").absolutePath,
            shellDbPath = File(cacheDir, "shell-store.sqlite").absolutePath,
            deviceId = "android-${BuildConfig.APPLICATION_ID}",
            deviceName = Build.MODEL?.takeIf { it.isNotBlank() } ?: "Android",
            penChannel = channel.wireName,
        )
        val bridge = UniFFINativeClientBridge.tryOpen(config).getOrNull() ?: return null
        return LiveGoatCoreClient(
            bridge = bridge,
            penChannel = channel,
            scope = appScope,
        )
    }

    /**
     * Suspends until startup cutover migration settles to a terminal state
     * (`NoLegacyData`, `Completed`, `Incomplete`, or `Failed`), gating `M1-A`/`M1-INT` secret reads.
     */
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
                // All SharedPreferences and KeyStore disk IO runs strictly off the main thread.
                val legacyPrefs = getSharedPreferences(
                    LegacyExpoSecureStoreMigrator.LEGACY_PREFS_NAME,
                    MODE_PRIVATE,
                )
                if (legacyPrefs.all.isEmpty()) {
                    _cutoverMigrationState.value = CutoverMigrationState.NoLegacyData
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
}
