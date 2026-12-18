package si.goat.mobile.ui.workspace

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.material3.Scaffold
import androidx.compose.material3.VerticalDivider
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.flow.StateFlow
import si.goat.mobile.CutoverMigrationState
import si.goat.mobile.R
import si.goat.mobile.core.GoatCoreClient
import si.goat.mobile.core.LibrarySectionId
import si.goat.mobile.core.WorkspaceSnapshot
import si.goat.mobile.cutover.BiometricApprovalAuthorizer
import si.goat.mobile.features.gitwrite.M4BRoute
import si.goat.mobile.features.settings.M4CRoute
import si.goat.mobile.ui.components.GoatFeedbackBanner
import si.goat.mobile.ui.features.bots.BotsScreen
import si.goat.mobile.ui.features.inbox.InboxScreen
import si.goat.mobile.ui.features.library.LibraryScreen
import si.goat.mobile.ui.features.thread.ThreadDetailScreen
import si.goat.mobile.ui.features.thread.ThreadDraftStore
import si.goat.mobile.ui.features.threads.ThreadsScreen
import si.goat.mobile.ui.theme.GoatTheme
import si.goat.mobile.ui.theme.GoatTokens

@Composable
internal fun CompactBottomBarWorkspace(
    snapshot: WorkspaceSnapshot,
    coreClient: GoatCoreClient,
    cutoverState: CutoverMigrationState,
    cutoverStateFlow: StateFlow<CutoverMigrationState>,
    showTopCutoverAlert: Boolean,
    workspaceNotice: String?,
    onDismissWorkspaceNotice: () -> Unit,
    onRetryCutover: () -> Unit,
    selectedTab: WorkspaceTab,
    activeLibrarySection: LibrarySectionId?,
    isPreviewDemoActive: Boolean,
    onTogglePreviewDemo: (() -> Unit)?,
    biometricAuthorizer: BiometricApprovalAuthorizer,
    onSelectTab: (WorkspaceTab) -> Unit,
    onOpenPairing: () -> Unit,
    onOpenThread: (String) -> Unit,
    onCreateNewThread: () -> Unit,
    onOpenM4ARoute: (M4ARoute) -> Unit,
    onOpenM4BRoute: (M4BRoute) -> Unit,
    onOpenM4CRoute: (M4CRoute) -> Unit,
    onSelectLibrarySection: (LibrarySectionId?) -> Unit,
) {
    val colors = GoatTheme.colors
    Scaffold(
        containerColor = colors.screen,
        topBar = {
            WorkspaceTabHeader(
                title = stringResource(selectedTab.labelRes),
                accountInitial = snapshot.accountInitial,
                onOpenAccount = onOpenPairing,
                trailingAction = {
                    WorkspaceHeaderIconButton(
                        iconRes = R.drawable.ic_goat_settings,
                        contentDescription = stringResource(R.string.action_pair_machine),
                        onClick = onOpenPairing,
                    )
                },
                subRow = if (showTopCutoverAlert || workspaceNotice != null) {
                    {
                        WorkspaceHeaderBanners(
                            cutoverState = if (showTopCutoverAlert) cutoverState else null,
                            workspaceNotice = workspaceNotice,
                            onRetryCutover = onRetryCutover,
                            onDismissNotice = onDismissWorkspaceNotice,
                        )
                    }
                } else {
                    null
                },
            )
        },
        bottomBar = {
            WorkspaceBottomNavBar(
                selectedTab = selectedTab,
                needsYouCount = snapshot.needsYouCount,
                onSelectTab = onSelectTab,
            )
        },
        floatingActionButton = {
            if (selectedTab == WorkspaceTab.BOTS || selectedTab == WorkspaceTab.THREADS) {
                NewThreadFab(onClick = onCreateNewThread)
            }
        },
    ) { innerPadding ->
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding),
        ) {
            TabContentHost(
                selectedTab = selectedTab,
                coreClient = coreClient,
                cutoverStateFlow = cutoverStateFlow,
                onRetryCutover = onRetryCutover,
                activeLibrarySection = activeLibrarySection,
                isPreviewDemoActive = isPreviewDemoActive,
                onTogglePreviewDemo = onTogglePreviewDemo,
                biometricAuthorizer = biometricAuthorizer,
                onOpenPairing = onOpenPairing,
                onOpenThread = onOpenThread,
                onOpenM4ARoute = onOpenM4ARoute,
                onOpenM4BRoute = onOpenM4BRoute,
                onOpenM4CRoute = onOpenM4CRoute,
                onSelectLibrarySection = onSelectLibrarySection,
            )
        }
    }
}

@Composable
internal fun AdaptiveRailWorkspace(
    windowLayout: WorkspaceWindowLayout,
    snapshot: WorkspaceSnapshot,
    coreClient: GoatCoreClient,
    draftStore: ThreadDraftStore,
    cutoverState: CutoverMigrationState,
    cutoverStateFlow: StateFlow<CutoverMigrationState>,
    showTopCutoverAlert: Boolean,
    workspaceNotice: String?,
    onDismissWorkspaceNotice: () -> Unit,
    onRetryCutover: () -> Unit,
    selectedTab: WorkspaceTab,
    selectedThreadId: String?,
    activeLibrarySection: LibrarySectionId?,
    isPreviewDemoActive: Boolean,
    onTogglePreviewDemo: (() -> Unit)?,
    biometricAuthorizer: BiometricApprovalAuthorizer,
    onSelectTab: (WorkspaceTab) -> Unit,
    onOpenPairing: () -> Unit,
    onOpenThread: (String) -> Unit,
    onCreateNewThread: () -> Unit,
    onOpenM4ARoute: (M4ARoute) -> Unit,
    onOpenM4BRoute: (M4BRoute) -> Unit,
    onOpenM4CRoute: (M4CRoute) -> Unit,
    onSelectLibrarySection: (LibrarySectionId?) -> Unit,
) {
    val colors = GoatTheme.colors
    Row(
        modifier = Modifier
            .fillMaxSize()
            .background(colors.screen)
            .windowInsetsPadding(WindowInsets.navigationBars),
    ) {
        WorkspaceSideRail(
            usesWideRail = windowLayout.usesWideRail,
            selectedTab = selectedTab,
            needsYouCount = snapshot.needsYouCount,
            onSelectTab = onSelectTab,
            onCreateNewThread = onCreateNewThread,
        )

        VerticalDivider(thickness = GoatTokens.BorderWidth, color = colors.divider)

        Column(
            modifier = Modifier
                .weight(if (windowLayout.showsSplitDetailPane) 0.44f else 1f)
                .fillMaxHeight(),
        ) {
            WorkspaceTabHeader(
                title = stringResource(selectedTab.labelRes),
                accountInitial = snapshot.accountInitial,
                onOpenAccount = onOpenPairing,
                trailingAction = {
                    WorkspaceHeaderIconButton(
                        iconRes = R.drawable.ic_goat_settings,
                        contentDescription = stringResource(R.string.action_pair_machine),
                        onClick = onOpenPairing,
                    )
                },
                subRow = if (showTopCutoverAlert || workspaceNotice != null) {
                    {
                        WorkspaceHeaderBanners(
                            cutoverState = if (showTopCutoverAlert) cutoverState else null,
                            workspaceNotice = workspaceNotice,
                            onRetryCutover = onRetryCutover,
                            onDismissNotice = onDismissWorkspaceNotice,
                        )
                    }
                } else {
                    null
                },
            )
            Box(modifier = Modifier.weight(1f).fillMaxWidth()) {
                TabContentHost(
                    selectedTab = selectedTab,
                    coreClient = coreClient,
                    cutoverStateFlow = cutoverStateFlow,
                    onRetryCutover = onRetryCutover,
                    activeLibrarySection = activeLibrarySection,
                    isPreviewDemoActive = isPreviewDemoActive,
                    onTogglePreviewDemo = onTogglePreviewDemo,
                    biometricAuthorizer = biometricAuthorizer,
                    onOpenPairing = onOpenPairing,
                    onOpenThread = onOpenThread,
                    onOpenM4ARoute = onOpenM4ARoute,
                    onOpenM4BRoute = onOpenM4BRoute,
                    onOpenM4CRoute = onOpenM4CRoute,
                    onSelectLibrarySection = onSelectLibrarySection,
                )
            }
        }

        if (windowLayout.showsSplitDetailPane) {
            VerticalDivider(thickness = GoatTokens.BorderWidth, color = colors.divider)
            Box(
                modifier = Modifier
                    .weight(0.56f)
                    .fillMaxHeight(),
            ) {
                val activeId = selectedThreadId
                if (activeId != null) {
                    ThreadDetailScreen(
                        threadId = activeId,
                        coreClient = coreClient,
                        onNavigateBack = null,
                        draftStore = draftStore,
                        isPreviewDemoActive = isPreviewDemoActive,
                        biometricAuthorizer = biometricAuthorizer,
                        onOpenM4BRoute = onOpenM4BRoute,
                    )
                } else {
                    SplitDetailEmptyPane(onStartThread = onCreateNewThread)
                }
            }
        }
    }
}

@Composable
private fun WorkspaceHeaderBanners(
    cutoverState: CutoverMigrationState?,
    workspaceNotice: String?,
    onRetryCutover: () -> Unit,
    onDismissNotice: () -> Unit,
) {
    Column(
        modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        when (cutoverState) {
            is CutoverMigrationState.Incomplete -> GoatFeedbackBanner(
                message = "Cutover migration incomplete (${cutoverState.report.failures.size} key(s) pending).",
                isWarning = true,
                actionLabel = "Retry",
                onAction = onRetryCutover,
            )
            is CutoverMigrationState.Failed -> GoatFeedbackBanner(
                message = "Cutover migration failed (${cutoverState.errorCategory}).",
                isDanger = true,
                actionLabel = "Retry",
                onAction = onRetryCutover,
            )
            else -> Unit
        }
        if (workspaceNotice != null) {
            GoatFeedbackBanner(
                message = workspaceNotice,
                isWarning = true,
                onDismiss = onDismissNotice,
            )
        }
    }
}

@Composable
private fun TabContentHost(
    selectedTab: WorkspaceTab,
    coreClient: GoatCoreClient,
    cutoverStateFlow: StateFlow<CutoverMigrationState>,
    onRetryCutover: () -> Unit,
    activeLibrarySection: LibrarySectionId?,
    isPreviewDemoActive: Boolean,
    onTogglePreviewDemo: (() -> Unit)?,
    biometricAuthorizer: BiometricApprovalAuthorizer,
    onOpenPairing: () -> Unit,
    onOpenThread: (String) -> Unit,
    onOpenM4ARoute: (M4ARoute) -> Unit,
    onOpenM4BRoute: (M4BRoute) -> Unit,
    onOpenM4CRoute: (M4CRoute) -> Unit,
    onSelectLibrarySection: (LibrarySectionId?) -> Unit,
) {
    when (selectedTab) {
        WorkspaceTab.BOTS -> BotsScreen(
            coreClient = coreClient,
            onOpenPairing = onOpenPairing,
            onOpenThread = onOpenThread,
            onSelectBot = { bot -> onOpenThread("bot:${bot.id}") },
        )

        WorkspaceTab.THREADS -> ThreadsScreen(
            coreClient = coreClient,
            onOpenPairing = onOpenPairing,
            onOpenThread = onOpenThread,
        )

        WorkspaceTab.INBOX -> InboxScreen(
            coreClient = coreClient,
            onOpenPairing = onOpenPairing,
            onOpenThread = onOpenThread,
            biometricAuthorizer = biometricAuthorizer,
        )

        WorkspaceTab.LIBRARY -> LibraryScreen(
            coreClient = coreClient,
            cutoverStateFlow = cutoverStateFlow,
            onRetryCutover = onRetryCutover,
            onOpenPairing = onOpenPairing,
            isPreviewDemoActive = isPreviewDemoActive,
            onTogglePreviewDemo = onTogglePreviewDemo,
            selectedSectionOverride = activeLibrarySection,
            onSelectSectionCallback = onSelectLibrarySection,
            onOpenM4ARoute = onOpenM4ARoute,
            onOpenM4BRoute = onOpenM4BRoute,
            onOpenM4CRoute = onOpenM4CRoute,
        )
    }
}
