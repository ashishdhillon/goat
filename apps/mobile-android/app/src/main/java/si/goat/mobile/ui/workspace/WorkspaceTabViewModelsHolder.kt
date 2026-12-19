package si.goat.mobile.ui.workspace

import androidx.lifecycle.ViewModel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.StateFlow
import si.goat.mobile.CutoverMigrationState
import si.goat.mobile.core.GoatCoreClient
import si.goat.mobile.ui.features.bots.BotsViewModel
import si.goat.mobile.ui.features.inbox.InboxBiometricAuthorizer
import si.goat.mobile.ui.features.inbox.InboxViewModel
import si.goat.mobile.ui.features.library.LibraryViewModel
import si.goat.mobile.ui.features.threads.ThreadsViewModel

/** The four tab view models, held at shell scope so tab switches and overlays never reset them. */
internal class WorkspaceTabViewModels(
    val bots: BotsViewModel,
    val threads: ThreadsViewModel,
    val inbox: InboxViewModel,
    val library: LibraryViewModel,
)

/**
 * Keeps the tab view models above activity recreation, so the Threads filter and search survive rotation and a
 * system dark-mode switch (pass-2 U1-37); they die with the process, as RN's tab state does (U1-38). The models
 * run on this holder's scope, cancelled in [onCleared]. Callbacks into the composition go through fields the
 * shell rebinds on every composition, so a recreated activity never receives calls meant for the old one.
 */
internal class WorkspaceTabViewModelsHolder : ViewModel() {
    private var scope: CoroutineScope? = null
    private var client: GoatCoreClient? = null
    private var cutoverFlow: StateFlow<CutoverMigrationState>? = null
    private var models: WorkspaceTabViewModels? = null

    var openThread: (String) -> Unit = {}
    var retryCutover: () -> Unit = {}
    var biometricAuthorizer: InboxBiometricAuthorizer? = null

    fun models(
        coreClient: GoatCoreClient,
        cutoverStateFlow: StateFlow<CutoverMigrationState>,
        isPreviewDemoActive: Boolean,
    ): WorkspaceTabViewModels {
        models?.takeIf { client === coreClient && cutoverFlow === cutoverStateFlow }?.let { return it }
        scope?.cancel()
        val modelScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        scope = modelScope
        client = coreClient
        cutoverFlow = cutoverStateFlow
        return WorkspaceTabViewModels(
            bots = BotsViewModel(coreClient = coreClient, scope = modelScope, onOpenThread = { openThread(it) }),
            threads = ThreadsViewModel(coreClient = coreClient, scope = modelScope),
            inbox = InboxViewModel(
                coreClient = coreClient,
                scope = modelScope,
                biometricAuthorizer = { reason ->
                    checkNotNull(biometricAuthorizer) { "No biometric authorizer bound" }.authorizeApproval(reason)
                },
            ),
            library = LibraryViewModel(
                coreClient = coreClient,
                cutoverStateFlow = cutoverStateFlow,
                onRetryCutover = { retryCutover() },
                isPreviewDemoActive = isPreviewDemoActive,
                scope = modelScope,
            ),
        ).also { models = it }
    }

    override fun onCleared() {
        scope?.cancel()
    }
}
