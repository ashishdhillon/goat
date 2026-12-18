package si.goat.mobile.ui.workspace

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import si.goat.mobile.CutoverMigrationState
import si.goat.mobile.core.CoreActionResult
import si.goat.mobile.core.FfiMetricsProvider
import si.goat.mobile.core.GoatCoreClient
import si.goat.mobile.core.HostScopedThreadId
import si.goat.mobile.core.LibrarySectionId
import si.goat.mobile.cutover.BiometricApprovalAuthorizer
import si.goat.mobile.cutover.FailClosedBiometricApprovalAuthorizer
import si.goat.mobile.features.gitwrite.M4BRoute
import si.goat.mobile.features.settings.M4CRoute
import si.goat.mobile.ui.features.pairing.PairingScreen
import si.goat.mobile.ui.features.thread.ThreadDetailScreen
import si.goat.mobile.ui.features.thread.ThreadDraftStore
import si.goat.mobile.ui.theme.GoatTheme

private enum class ActiveOverlay {
    NONE,
    PAIRING,
    THREAD,
    M4A,
    M4B,
    M4C,
}

@Composable
fun GoatWorkspaceApp(
    coreClient: GoatCoreClient,
    cutoverStateFlow: StateFlow<CutoverMigrationState> = remember {
        MutableStateFlow(CutoverMigrationState.NoLegacyData)
    },
    onRetryCutover: () -> Unit = {},
    isPreviewDemoActive: Boolean = false,
    onTogglePreviewDemo: (() -> Unit)? = null,
    biometricAuthorizer: BiometricApprovalAuthorizer = remember { FailClosedBiometricApprovalAuthorizer() },
    ffiMetricsProvider: FfiMetricsProvider? = null,
    pendingDeepLinkUrl: String? = null,
    onConsumeDeepLink: () -> Unit = {},
    modifier: Modifier = Modifier,
) {
    val snapshot by coreClient.workspace.collectAsStateWithLifecycle()
    val cutoverState by cutoverStateFlow.collectAsStateWithLifecycle()
    val scope = rememberCoroutineScope()
    val draftStore = remember(coreClient) { ThreadDraftStore() }

    var selectedTab by rememberSaveable { mutableStateOf(WorkspaceTab.THREADS) }
    var activeOverlay by rememberSaveable { mutableStateOf(ActiveOverlay.NONE) }
    var activeM4ARoute by rememberSaveable { mutableStateOf<M4ARoute?>(null) }
    var activeM4BRoute by rememberSaveable { mutableStateOf<M4BRoute?>(null) }
    var activeM4CRoute by rememberSaveable { mutableStateOf<M4CRoute?>(null) }
    var selectedThreadKey by rememberSaveable { mutableStateOf<String?>(null) }
    var pendingPairingUrl by rememberSaveable { mutableStateOf<String?>(null) }
    var activeLibrarySection by rememberSaveable { mutableStateOf<LibrarySectionId?>(null) }
    var workspaceNotice by remember(coreClient) { mutableStateOf<String?>(null) }

    val selectedScopedThread = selectedThreadKey?.let { HostScopedThreadId.parse(it) }
    val selectedThreadId = selectedScopedThread?.trimmedThreadId?.takeIf { it.isNotEmpty() }

    LaunchedEffect(coreClient) {
        selectedThreadKey = null
        workspaceNotice = null
        if (activeOverlay == ActiveOverlay.THREAD) {
            activeOverlay = ActiveOverlay.NONE
        }
    }

    LaunchedEffect(pendingDeepLinkUrl) {
        val raw = pendingDeepLinkUrl ?: return@LaunchedEffect
        when (val destination = GoatDeepLinkRouter.resolve(raw)) {
            is GoatDeepLinkDestination.Pairing -> {
                activeM4ARoute = null
                activeM4BRoute = null
                activeM4CRoute = null
                pendingPairingUrl = destination.rawUrl
                activeOverlay = ActiveOverlay.PAIRING
            }
            is GoatDeepLinkDestination.Thread -> {
                activeM4ARoute = null
                activeM4BRoute = null
                activeM4CRoute = null
                selectedThreadKey = destination.scopedId.canonicalKey
                activeOverlay = ActiveOverlay.THREAD
            }
            is GoatDeepLinkDestination.Tab -> {
                selectedTab = destination.tab
                activeOverlay = ActiveOverlay.NONE
                activeM4ARoute = null
                activeM4BRoute = null
                activeM4CRoute = null
            }
            is GoatDeepLinkDestination.M4A -> {
                activeM4ARoute = destination.route
                activeM4BRoute = null
                activeM4CRoute = null
                activeOverlay = ActiveOverlay.M4A
            }
            is GoatDeepLinkDestination.M4B -> {
                activeM4ARoute = null
                activeM4BRoute = destination.route
                activeM4CRoute = null
                activeOverlay = ActiveOverlay.M4B
            }
            is GoatDeepLinkDestination.M4C -> {
                activeM4ARoute = null
                activeM4BRoute = null
                activeM4CRoute = destination.route
                activeOverlay = ActiveOverlay.M4C
            }
            null -> workspaceNotice = "Unsupported deep link format."
        }
        onConsumeDeepLink()
    }

    BoxWithConstraints(
        modifier = modifier
            .fillMaxSize()
            .background(GoatTheme.colors.screen),
    ) {
        val windowLayout = WorkspaceWindowLayout.fromWidth(maxWidth)

        // Normalize thread overlay across compact <-> expanded split transitions so BackHandler
        // never intercepts an invisible overlay.
        LaunchedEffect(windowLayout.showsSplitDetailPane) {
            if (windowLayout.showsSplitDetailPane && activeOverlay == ActiveOverlay.THREAD) {
                activeOverlay = ActiveOverlay.NONE
            }
        }

        val effectiveOverlay = when {
            activeOverlay == ActiveOverlay.PAIRING -> ActiveOverlay.PAIRING
            activeOverlay == ActiveOverlay.M4A && activeM4ARoute != null -> ActiveOverlay.M4A
            activeOverlay == ActiveOverlay.M4B && activeM4BRoute != null -> ActiveOverlay.M4B
            activeOverlay == ActiveOverlay.M4C && activeM4CRoute != null -> ActiveOverlay.M4C
            activeOverlay == ActiveOverlay.THREAD &&
                !windowLayout.showsSplitDetailPane &&
                !selectedThreadId.isNullOrBlank() -> ActiveOverlay.THREAD
            else -> ActiveOverlay.NONE
        }

        val dismissOverlays: () -> Unit = {
            activeOverlay = ActiveOverlay.NONE
            activeM4ARoute = null
            activeM4BRoute = null
            activeM4CRoute = null
            pendingPairingUrl = null
        }

        BackHandler(enabled = effectiveOverlay != ActiveOverlay.NONE) {
            dismissOverlays()
        }

        val openM4ARoute: (M4ARoute) -> Unit = { route ->
            activeM4ARoute = route
            activeM4BRoute = null
            activeM4CRoute = null
            activeOverlay = ActiveOverlay.M4A
        }
        val openM4BRoute: (M4BRoute) -> Unit = { route ->
            activeM4ARoute = null
            activeM4BRoute = route
            activeM4CRoute = null
            activeOverlay = ActiveOverlay.M4B
        }
        val openM4CRoute: (M4CRoute) -> Unit = { route ->
            activeM4ARoute = null
            activeM4BRoute = null
            activeM4CRoute = route
            activeOverlay = ActiveOverlay.M4C
        }

        val openThread: (String) -> Unit = { rawThreadId ->
            if (rawThreadId.isNotBlank()) {
                workspaceNotice = null
                val matchingThread = snapshot.threads.firstOrNull { it.id == rawThreadId }
                val activeHostId = snapshot.hosts.firstOrNull { it.isActive }?.id.orEmpty()
                val machineId = matchingThread?.environmentId?.takeIf { it.isNotBlank() } ?: activeHostId
                selectedThreadKey = HostScopedThreadId.parse(rawThreadId, fallbackMachineId = machineId).canonicalKey
                if (!windowLayout.showsSplitDetailPane) {
                    activeOverlay = ActiveOverlay.THREAD
                }
            }
        }
        val createNewThread: () -> Unit = {
            scope.launch {
                val (result, createdId) = coreClient.createThread()
                when (result) {
                    CoreActionResult.Accepted -> {
                        if (!createdId.isNullOrBlank()) {
                            openThread(createdId)
                        } else {
                            workspaceNotice = "Could not create thread: host returned no thread ID."
                        }
                    }
                    is CoreActionResult.QueuedOffline -> workspaceNotice = result.message
                    is CoreActionResult.Unavailable -> workspaceNotice = result.reason
                    is CoreActionResult.Rejected -> workspaceNotice = result.message
                }
            }
        }

        if (effectiveOverlay == ActiveOverlay.PAIRING) {
            PairingScreen(
                coreClient = coreClient,
                cutoverStateFlow = cutoverStateFlow,
                onRetryCutover = onRetryCutover,
                onNavigateBack = dismissOverlays,
                isPreviewDemoActive = isPreviewDemoActive,
                onTogglePreviewDemo = onTogglePreviewDemo,
                initialPairingInput = pendingPairingUrl,
            )
            return@BoxWithConstraints
        }

        if (effectiveOverlay == ActiveOverlay.THREAD) {
            ThreadDetailScreen(
                threadId = selectedThreadId!!,
                coreClient = coreClient,
                onNavigateBack = dismissOverlays,
                draftStore = draftStore,
                isPreviewDemoActive = isPreviewDemoActive,
                biometricAuthorizer = biometricAuthorizer,
                onOpenM4BRoute = openM4BRoute,
            )
            return@BoxWithConstraints
        }

        if (effectiveOverlay == ActiveOverlay.M4A ||
            effectiveOverlay == ActiveOverlay.M4B ||
            effectiveOverlay == ActiveOverlay.M4C
        ) {
            val rendered = WorkspaceM4OverlayHost(
                activeM4ARoute = activeM4ARoute,
                activeM4BRoute = activeM4BRoute,
                activeM4CRoute = activeM4CRoute,
                selectedThreadId = selectedThreadId,
                coreClient = coreClient,
                cutoverStateFlow = cutoverStateFlow,
                isPreviewDemoActive = isPreviewDemoActive,
                biometricAuthorizer = biometricAuthorizer,
                ffiMetricsProvider = ffiMetricsProvider,
                onDismiss = dismissOverlays,
                onJumpToM4A = openM4ARoute,
                onOpenPairing = { activeOverlay = ActiveOverlay.PAIRING },
                onOpenThread = openThread,
                onApplyTheme = { mode -> scope.launch { coreClient.updateAppTheme(mode) } },
            )
            if (rendered) return@BoxWithConstraints
        }

        val showTopCutoverAlert = cutoverState is CutoverMigrationState.Incomplete ||
            cutoverState is CutoverMigrationState.Failed

        if (windowLayout.usesNavigationRail) {
            AdaptiveRailWorkspace(
                windowLayout = windowLayout,
                snapshot = snapshot,
                coreClient = coreClient,
                draftStore = draftStore,
                cutoverState = cutoverState,
                cutoverStateFlow = cutoverStateFlow,
                showTopCutoverAlert = showTopCutoverAlert,
                workspaceNotice = workspaceNotice,
                onDismissWorkspaceNotice = { workspaceNotice = null },
                onRetryCutover = onRetryCutover,
                selectedTab = selectedTab,
                selectedThreadId = selectedThreadId,
                activeLibrarySection = activeLibrarySection,
                isPreviewDemoActive = isPreviewDemoActive,
                onTogglePreviewDemo = onTogglePreviewDemo,
                biometricAuthorizer = biometricAuthorizer,
                onSelectTab = { tab ->
                    selectedTab = tab
                    activeLibrarySection = null
                },
                onOpenPairing = { activeOverlay = ActiveOverlay.PAIRING },
                onOpenThread = openThread,
                onCreateNewThread = createNewThread,
                onOpenM4ARoute = openM4ARoute,
                onOpenM4BRoute = openM4BRoute,
                onOpenM4CRoute = openM4CRoute,
                onSelectLibrarySection = { section ->
                    when (section) {
                        LibrarySectionId.PULL_REQUESTS -> openM4ARoute(M4ARoute.PULL_REQUESTS)
                        LibrarySectionId.NOTES -> openM4BRoute(M4BRoute.NOTES)
                        LibrarySectionId.MEDIA_STUDIO -> openM4BRoute(M4BRoute.MEDIA_STUDIO)
                        LibrarySectionId.ARTIFACTS -> openM4ARoute(M4ARoute.FILES)
                        LibrarySectionId.USAGE -> openM4CRoute(M4CRoute.DIAGNOSTICS)
                        LibrarySectionId.ARCHIVE -> openM4BRoute(M4BRoute.MEMORY)
                        null -> activeLibrarySection = null
                    }
                },
            )
        } else {
            CompactBottomBarWorkspace(
                snapshot = snapshot,
                coreClient = coreClient,
                cutoverState = cutoverState,
                cutoverStateFlow = cutoverStateFlow,
                showTopCutoverAlert = showTopCutoverAlert,
                workspaceNotice = workspaceNotice,
                onDismissWorkspaceNotice = { workspaceNotice = null },
                onRetryCutover = onRetryCutover,
                selectedTab = selectedTab,
                activeLibrarySection = activeLibrarySection,
                isPreviewDemoActive = isPreviewDemoActive,
                onTogglePreviewDemo = onTogglePreviewDemo,
                biometricAuthorizer = biometricAuthorizer,
                onSelectTab = { tab ->
                    selectedTab = tab
                    activeLibrarySection = null
                },
                onOpenPairing = { activeOverlay = ActiveOverlay.PAIRING },
                onOpenThread = openThread,
                onCreateNewThread = createNewThread,
                onOpenM4ARoute = openM4ARoute,
                onOpenM4BRoute = openM4BRoute,
                onOpenM4CRoute = openM4CRoute,
                onSelectLibrarySection = { section ->
                    when (section) {
                        LibrarySectionId.PULL_REQUESTS -> openM4ARoute(M4ARoute.PULL_REQUESTS)
                        LibrarySectionId.NOTES -> openM4BRoute(M4BRoute.NOTES)
                        LibrarySectionId.MEDIA_STUDIO -> openM4BRoute(M4BRoute.MEDIA_STUDIO)
                        LibrarySectionId.ARTIFACTS -> openM4ARoute(M4ARoute.FILES)
                        LibrarySectionId.USAGE -> openM4CRoute(M4CRoute.DIAGNOSTICS)
                        LibrarySectionId.ARCHIVE -> openM4BRoute(M4BRoute.MEMORY)
                        null -> activeLibrarySection = null
                    }
                },
            )
        }
    }
}
