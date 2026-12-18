package si.goat.mobile.ui.workspace

import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import kotlinx.coroutines.flow.StateFlow
import si.goat.mobile.BuildConfig
import si.goat.mobile.CutoverMigrationState
import si.goat.mobile.core.AppThemeMode
import si.goat.mobile.core.DiffScope
import si.goat.mobile.core.FfiMetricsProvider
import si.goat.mobile.core.GoatCoreClient
import si.goat.mobile.features.diagnostics.LiveDiagnosticsService
import si.goat.mobile.features.diagnostics.PreviewDiagnosticsService
import si.goat.mobile.features.diffviewer.DiffViewerScreen
import si.goat.mobile.features.filesbrowser.FilesBrowserScreen
import si.goat.mobile.features.gitwrite.M4BParityClients
import si.goat.mobile.features.gitwrite.M4BRoute
import si.goat.mobile.features.gitwrite.M4BScreenFactory
import si.goat.mobile.features.gitwrite.unconfigured
import si.goat.mobile.features.notifications.NotificationDeepLinkTarget
import si.goat.mobile.features.pullrequests.PullRequestsScreen
import si.goat.mobile.features.settings.M4CBiometricAuthorizer
import si.goat.mobile.features.settings.M4CBiometricOutcome
import si.goat.mobile.features.settings.M4CCutoverGateProvider
import si.goat.mobile.features.settings.M4CCutoverGateStatus
import si.goat.mobile.features.settings.M4CRoute
import si.goat.mobile.features.settings.M4CScreenCallbacks
import si.goat.mobile.features.settings.M4CScreenFactory
import si.goat.mobile.features.settings.M4CServiceContainer
import si.goat.mobile.features.terminal.TerminalScreen
import si.goat.mobile.cutover.BiometricApprovalAuthorizer
import si.goat.mobile.cutover.BiometricApprovalOutcome

/**
 * Renders any active M4-A (4 dev surfaces), M4-B (5 parity surfaces), or M4-C (5 operations
 * surfaces) route overlay in <= 5 lines per registry, keeping `WorkspaceShell.kt` crisp and
 * strictly below the 600-line ceiling.
 */
@Composable
internal fun WorkspaceM4OverlayHost(
    activeM4ARoute: M4ARoute?,
    activeM4BRoute: M4BRoute?,
    activeM4CRoute: M4CRoute?,
    selectedThreadId: String?,
    coreClient: GoatCoreClient,
    cutoverStateFlow: StateFlow<CutoverMigrationState>,
    isPreviewDemoActive: Boolean,
    biometricAuthorizer: BiometricApprovalAuthorizer,
    ffiMetricsProvider: FfiMetricsProvider?,
    onDismiss: () -> Unit,
    onJumpToM4A: (M4ARoute) -> Unit,
    onOpenPairing: () -> Unit,
    onOpenThread: (String) -> Unit,
    onApplyTheme: (AppThemeMode) -> Unit,
    modifier: Modifier = Modifier,
): Boolean {
    if (activeM4ARoute != null) {
        when (activeM4ARoute) {
            M4ARoute.DIFF -> DiffViewerScreen(
                threadId = selectedThreadId,
                coreClient = coreClient,
                initialScope = DiffScope.BRANCH_BASE,
                onNavigateBack = onDismiss,
                modifier = modifier,
            )
            M4ARoute.FILES -> FilesBrowserScreen(
                threadId = selectedThreadId,
                coreClient = coreClient,
                onNavigateBack = onDismiss,
                modifier = modifier,
            )
            M4ARoute.TERMINAL -> TerminalScreen(
                threadId = selectedThreadId,
                coreClient = coreClient,
                onNavigateBack = onDismiss,
                modifier = modifier,
            )
            M4ARoute.PULL_REQUESTS -> PullRequestsScreen(
                coreClient = coreClient,
                onNavigateBack = onDismiss,
                onJumpToDiff = { onJumpToM4A(M4ARoute.DIFF) },
                modifier = modifier,
            )
        }
        return true
    }

    val cutoverGate = remember(cutoverStateFlow) {
        object : M4CCutoverGateProvider {
            override suspend fun evaluate(operation: String): M4CCutoverGateStatus =
                when (val state = cutoverStateFlow.value) {
                    is CutoverMigrationState.NoLegacyData,
                    is CutoverMigrationState.Completed,
                    -> M4CCutoverGateStatus.Allowed
                    is CutoverMigrationState.Pending,
                    is CutoverMigrationState.Running,
                    -> M4CCutoverGateStatus.Blocked("Credential migration is still running before $operation.")
                    is CutoverMigrationState.Incomplete ->
                        M4CCutoverGateStatus.Blocked("Credential migration incomplete (${state.report.failures.size} key(s)).")
                    is CutoverMigrationState.Failed ->
                        M4CCutoverGateStatus.Blocked("Credential migration failed (${state.errorCategory}).")
                }
        }
    }

    if (activeM4BRoute != null) {
        val m4bClients = remember(isPreviewDemoActive, cutoverGate) {
            if (BuildConfig.DEBUG && isPreviewDemoActive) {
                M4BParityClients.preview(isOffline = false)
            } else {
                M4BParityClients.unconfigured(cutoverGate = cutoverGate)
            }
        }
        M4BScreenFactory.Screen(
            route = activeM4BRoute,
            clients = m4bClients,
            onBack = onDismiss,
            modifier = modifier,
        )
        return true
    }

    if (activeM4CRoute != null) {
        val m4cServices = remember(isPreviewDemoActive, cutoverGate, biometricAuthorizer, ffiMetricsProvider) {
            val bridgedBio = object : M4CBiometricAuthorizer {
                override suspend fun authorize(reason: String): M4CBiometricOutcome =
                    when (val outcome = biometricAuthorizer.authorize(reason)) {
                        BiometricApprovalOutcome.Authorized -> M4CBiometricOutcome.Authorized
                        is BiometricApprovalOutcome.Denied -> M4CBiometricOutcome.Denied(outcome.reason)
                    }
            }
            val base = if (BuildConfig.DEBUG && isPreviewDemoActive) {
                M4CServiceContainer.preview(biometricAuthorizer = bridgedBio).copy(
                    diagnostics = PreviewDiagnosticsService(ffiMetricsProvider = ffiMetricsProvider),
                )
            } else {
                M4CServiceContainer.unconfigured().copy(
                    biometricAuthorizer = bridgedBio,
                    diagnostics = LiveDiagnosticsService(
                        ffiMetricsProvider = ffiMetricsProvider,
                        penChannel = coreClient.penChannel,
                    ),
                )
            }
            base.cutoverGated(cutoverGate)
        }
        M4CScreenFactory.Render(
            route = activeM4CRoute,
            services = m4cServices,
            callbacks = M4CScreenCallbacks(
                onNavigateBack = onDismiss,
                onAppearanceApplied = onApplyTheme,
                onPairNewMachine = {
                    onDismiss()
                    onOpenPairing()
                },
                onOpenDeepLink = { target ->
                    onDismiss()
                    when (target) {
                        is NotificationDeepLinkTarget.Thread -> onOpenThread(target.threadId)
                        is NotificationDeepLinkTarget.Approval -> onOpenThread(target.threadId)
                        is NotificationDeepLinkTarget.PullRequest -> onJumpToM4A(M4ARoute.PULL_REQUESTS)
                        is NotificationDeepLinkTarget.Machine -> onOpenPairing()
                        is NotificationDeepLinkTarget.FleetBot -> onOpenThread("bot:${target.botId}")
                    }
                },
            ),
            modifier = modifier,
        )
        return true
    }

    return false
}
