package si.goat.mobile.ui.workspace

import androidx.activity.compose.LocalOnBackPressedDispatcherOwner
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.isImeVisible
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import si.goat.mobile.CutoverMigrationState
import si.goat.mobile.core.BotSummary
import si.goat.mobile.core.GoatCoreClient
import si.goat.mobile.core.LibrarySectionId
import si.goat.mobile.core.WorkspaceSnapshot
import si.goat.mobile.navigation.GoatDestinationRegistry
import si.goat.mobile.navigation.GoatNavigationHost
import si.goat.mobile.navigation.GoatNavigationState
import si.goat.mobile.navigation.GoatNavigator
import si.goat.mobile.navigation.GoatNavigatorEffects
import si.goat.mobile.navigation.GoatRoute
import si.goat.mobile.navigation.GoatRouteName
import si.goat.mobile.navigation.GoatThreadRef
import si.goat.mobile.navigation.GoatThreadTarget
import si.goat.mobile.navigation.open
import si.goat.mobile.ui.features.bots.BotsScreen
import si.goat.mobile.ui.features.inbox.FailClosedInboxBiometricAuthorizer
import si.goat.mobile.ui.features.inbox.InboxBiometricAuthorizer
import si.goat.mobile.ui.features.inbox.InboxScreen
import si.goat.mobile.ui.features.library.DEFAULT_NAVIGABLE_LIBRARY_SECTIONS
import si.goat.mobile.ui.features.library.LibraryScreen
import si.goat.mobile.ui.features.thread.ThreadDraftStore
import si.goat.mobile.ui.features.threads.ThreadsScreen
import si.goat.mobile.ui.theme.GoatTheme

internal fun isLibrarySectionNavigable(sectionId: LibrarySectionId): Boolean =
    sectionId in DEFAULT_NAVIGABLE_LIBRARY_SECTIONS

/**
 * Bottom clearance the floating dock needs below a tab's list (RN WorkspaceFloatingDockClearanceContext,
 * WorkspaceRootScreen.android.tsx:183-209). Tab bodies apply it as list content padding.
 */
val LocalWorkspaceDockClearance = staticCompositionLocalOf { 0.dp }

/**
 * The workspace (RN `Home` with `WorkspaceRootScreen.android.tsx`) inside the navigation host: the tab header,
 * the retained tab panes, the floating dock and the account menu on phones, the rail on wide windows.
 * Navigation state lives in [navigation] (an activity ViewModel in the app), the tab view models in
 * [WorkspaceTabViewModelsHolder], so both survive rotation and a system dark-mode switch.
 */
@Composable
fun GoatWorkspaceApp(
    coreClient: GoatCoreClient,
    cutoverStateFlow: StateFlow<CutoverMigrationState> = remember {
        MutableStateFlow(CutoverMigrationState.NoLegacyData)
    },
    onRetryCutover: () -> Unit = {},
    isPreviewDemoActive: Boolean = false,
    onTogglePreviewDemo: (() -> Unit)? = null,
    biometricAuthorizer: InboxBiometricAuthorizer = remember { FailClosedInboxBiometricAuthorizer() },
    navigation: GoatNavigationState = remember { GoatNavigationState() },
    modifier: Modifier = Modifier,
) {
    val draftStore = remember(coreClient) { ThreadDraftStore() }
    val holder: WorkspaceTabViewModelsHolder = viewModel()
    val tabs = holder.models(coreClient, cutoverStateFlow, isPreviewDemoActive)
    val latestRetry by rememberUpdatedState(onRetryCutover)
    SideEffect {
        holder.retryCutover = { latestRetry() }
        holder.biometricAuthorizer = biometricAuthorizer
    }
    LaunchedEffect(tabs, isPreviewDemoActive) { tabs.library.setPreviewDemoActive(isPreviewDemoActive) }

    // The split pane's thread on wide windows, and the thread the pull request diff reads.
    var selectedThreadId by rememberSaveable { mutableStateOf<String?>(null) }
    val keyboard = LocalSoftwareKeyboardController.current
    val focusManager = LocalFocusManager.current
    val registry = remember(coreClient, draftStore, isPreviewDemoActive) {
        GoatDestinationRegistry().apply {
            registerWorkspaceDestinations(coreClient, draftStore, isPreviewDemoActive) { selectedThreadId }
        }
    }
    val navigator = remember(navigation, registry) {
        GoatNavigator(
            state = navigation,
            registry = registry,
            effects = GoatNavigatorEffects(dismissKeyboard = {
                focusManager.clearFocus()
                keyboard?.hide()
            }),
        )
    }
    // Links the activity received (cold start, onNewIntent) open once the registry exists (App.tsx:231-257).
    LaunchedEffect(navigator) {
        snapshotFlow { navigation.pendingLinkCount }.collect {
            navigation.takePendingLinks().forEach { navigator.open(it) }
        }
    }

    GoatNavigationHost(navigator = navigator, modifier = modifier) {
        WorkspaceHome(
            navigator = navigator,
            coreClient = coreClient,
            tabs = tabs,
            holder = holder,
            draftStore = draftStore,
            cutoverStateFlow = cutoverStateFlow,
            onRetryCutover = onRetryCutover,
            isPreviewDemoActive = isPreviewDemoActive,
            onTogglePreviewDemo = onTogglePreviewDemo,
            selectedThreadId = selectedThreadId,
            onSelectThreadId = { selectedThreadId = it },
        )
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun WorkspaceHome(
    navigator: GoatNavigator,
    coreClient: GoatCoreClient,
    tabs: WorkspaceTabViewModels,
    holder: WorkspaceTabViewModelsHolder,
    draftStore: ThreadDraftStore,
    cutoverStateFlow: StateFlow<CutoverMigrationState>,
    onRetryCutover: () -> Unit,
    isPreviewDemoActive: Boolean,
    onTogglePreviewDemo: (() -> Unit)?,
    selectedThreadId: String?,
    onSelectThreadId: (String) -> Unit,
) {
    val snapshot by coreClient.workspace.collectAsStateWithLifecycle()
    val hooks = rememberWorkspaceComposerHooks(navigator, coreClient)
    val selectedTab = navigator.selectedTab
    var menuOpen by rememberSaveable { mutableStateOf(false) }
    var pickingMachine by rememberSaveable { mutableStateOf(false) }
    val closeMenu = {
        menuOpen = false
        pickingMachine = false
    }
    // RN closes the popover when its screen loses focus (AccountMenuPopover.tsx:120-127).
    val covered = navigator.stack.isNotEmpty()
    LaunchedEffect(covered) { if (covered) closeMenu() }

    val router = remember { WorkspaceHomeBackRouter() }
    val homeBack = checkNotNull(LocalOnBackPressedDispatcherOwner.current)
    val lifecycleOwner = LocalLifecycleOwner.current
    DisposableEffect(homeBack, router) {
        homeBack.onBackPressedDispatcher.addCallback(lifecycleOwner, router)
        onDispose { router.remove() }
    }
    // Read here, not only inside the layout below, so this scope recomposes and the router sees the change.
    val overlayCloser: (() -> Unit)? = when {
        menuOpen -> closeMenu
        else -> null
    }
    SideEffect {
        router.selectedTab = selectedTab
        router.closeOverlay = overlayCloser
        router.onFallback = { navigator.selectTab(it) }
        router.refresh()
    }

    BoxWithConstraints(Modifier.fillMaxSize().background(GoatTheme.colors.screen)) {
        val windowLayout = WorkspaceWindowLayout.fromWidth(maxWidth)
        val openThread: (String) -> Unit = { threadId ->
            if (threadId.isNotBlank()) {
                onSelectThreadId(threadId)
                // Wide windows show the thread in the split pane beside the list (lane 12H owns that layout).
                if (!windowLayout.showsSplitDetailPane) {
                    navigator.selectDetail(GoatRoute.Thread(GoatThreadTarget.Existing(threadRefFor(threadId, snapshot))))
                }
            }
        }
        SideEffect { holder.openThread = openThread }

        val composer = resolveDockComposer(
            tab = selectedTab,
            settingsOpen = navigator.isSettingsOpen,
            canMessageGoat = navigator.canDraw(GoatRoute.GoatBot()),
            canStartNewTask = hooks.startNewTask != null,
            terminalsFilterOn = hooks.terminalsFilterOn,
            canOpenTerminalLauncher = hooks.openTerminalLauncher != null,
        )
        val onComposer: () -> Unit = {
            when (composer) {
                DockComposer.MESSAGE_GOAT -> navigator.selectDetail(GoatRoute.GoatBot())
                DockComposer.NEW_THREAD -> hooks.startNewTask?.invoke()
                DockComposer.NEW_TERMINAL -> hooks.openTerminalLauncher?.invoke()
                null -> Unit
            }
        }
        val visited = remember { LinkedHashSet<WorkspaceTab>() }.apply { add(selectedTab) }
        // Only sections with a registered RN destination open anything; RN's Library has no Archive section
        // (LibraryTabScreen.tsx:383-385), so the old switch to the Threads archive filter is gone.
        val onSelectLibrarySection: (LibrarySectionId?) -> Unit = { section ->
            if (section == LibrarySectionId.PULL_REQUESTS) navigator.navigate(GoatRoute.PullRequests)
        }
        // RN's pairing entry is Add Environment over Settings (BotsTabScreen.tsx:768-770); closed until registered.
        val openPairing: () -> Unit = {
            if (navigator.canOpen(GoatRouteName.Settings) && navigator.canOpen(GoatRouteName.SettingsEnvironmentNew)) {
                navigator.openSettings(checkNotNull(GoatRoute.settingsPageRoute(GoatRouteName.SettingsEnvironmentNew)))
            }
        }
        // RN opens the bot's GoatBot conversation (BotsTabScreen.tsx:495-510); nothing while it is unregistered.
        val openBot: (BotSummary) -> Unit = { bot ->
            val route = GoatRoute.GoatBot(botId = bot.id)
            if (navigator.canDraw(route)) navigator.selectDetail(route)
        }
        val header: @Composable () -> Unit = {
            WorkspaceTabHeader(
                title = stringResource(selectedTab.labelRes),
                accountInitial = snapshot.accountInitial,
                onOpenAccount = { menuOpen = true },
                trailingAction = WorkspaceTabHeaderSlots.trailing(selectedTab, tabs),
                titleSlot = WorkspaceTabHeaderSlots.title(selectedTab, tabs),
            )
        }
        val panes: @Composable () -> Unit = {
            WorkspaceTabPanes(selected = selectedTab, visited = visited, backRouter = router) { tab ->
                TabContentHost(
                    selectedTab = tab,
                    coreClient = coreClient,
                    tabViewModels = tabs,
                    cutoverStateFlow = cutoverStateFlow,
                    onRetryCutover = onRetryCutover,
                    isPreviewDemoActive = isPreviewDemoActive,
                    onTogglePreviewDemo = onTogglePreviewDemo,
                    onOpenPairing = openPairing,
                    onOpenThread = openThread,
                    onSelectBot = openBot,
                    onSelectLibrarySection = onSelectLibrarySection,
                )
            }
        }

        if (windowLayout.usesNavigationRail) {
            AdaptiveRailWorkspace(
                windowLayout = windowLayout,
                coreClient = coreClient,
                draftStore = draftStore,
                needsYouCount = snapshot.needsYouCount,
                selectedTab = selectedTab,
                selectedThreadId = selectedThreadId,
                isPreviewDemoActive = isPreviewDemoActive,
                onSelectTab = { navigator.selectTab(it) },
                onCreateNewThread = hooks.startNewTask,
                header = header,
                content = panes,
            )
        } else {
            val imeVisible = WindowInsets.isImeVisible
            val navInset: Dp = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()
            Box(Modifier.fillMaxSize()) {
                Column(Modifier.fillMaxSize()) {
                    header()
                    Box(Modifier.weight(1f).fillMaxWidth()) {
                        CompositionLocalProvider(
                            LocalWorkspaceDockClearance provides workspaceDockClearance(navInset, composer != null, imeVisible),
                        ) { panes() }
                    }
                }
                // RN unmounts the dock while the keyboard is up (WorkspaceMuseDock.tsx:143).
                if (!imeVisible) {
                    WorkspaceMuseDock(
                        selectedTab = selectedTab.takeUnless { navigator.isSettingsOpen },
                        needsYouCount = snapshot.needsYouCount,
                        composer = composer,
                        onComposer = onComposer,
                        onSelectTab = { navigator.selectTab(it) },
                        modifier = Modifier.align(Alignment.BottomCenter),
                    )
                }
            }
        }

        if (menuOpen) {
            val hosts = snapshot.hosts
            AccountMenuPopover(
                rows = accountMenuRows(navigator::canOpen, hosts.size),
                status = machineStatus(hosts),
                hosts = hosts,
                mediaStudioBadge = mediaStudioBadge(hosts, hooks.selectedMachineId),
                pairedHostsBadge = hosts.size,
                pickingMachine = pickingMachine,
                onPickingMachineChange = { pickingMachine = it },
                onClose = closeMenu,
                onRow = { row ->
                    val mediaTarget = mediaStudioTarget(hosts, hooks.selectedMachineId)
                    if (row == AccountMenuRow.MEDIA_STUDIO && mediaTarget == null) {
                        pickingMachine = true
                    } else {
                        closeMenu()
                        openAccountMenuRow(navigator, row, mediaTarget)
                    }
                },
                onPickMachine = { host ->
                    closeMenu()
                    navigator.navigate(GoatRoute.MediaStudio(host.id))
                },
            )
        }
    }
}

/** RN account menu row actions (AccountMenuPopover.tsx:206-212, 294-346). */
private fun openAccountMenuRow(navigator: GoatNavigator, row: AccountMenuRow, mediaTarget: String?) {
    fun page(name: GoatRouteName) = navigator.openSettings(checkNotNull(GoatRoute.settingsPageRoute(name)))
    when (row) {
        AccountMenuRow.ACCOUNT -> page(GoatRouteName.SettingsAccount)
        AccountMenuRow.PAIRED_HOSTS -> page(GoatRouteName.SettingsEnvironments)
        AccountMenuRow.PULL_REQUESTS -> navigator.navigate(GoatRoute.PullRequests)
        AccountMenuRow.MEDIA_STUDIO -> mediaTarget?.let { navigator.navigate(GoatRoute.MediaStudio(it)) }
        AccountMenuRow.USAGE -> page(GoatRouteName.SettingsUsage)
        // Android pushes the Settings list on the current stack (AccountMenuPopover.tsx:206-212).
        AccountMenuRow.SETTINGS -> navigator.navigate(GoatRoute.Settings)
        AccountMenuRow.PAIR_MACHINE -> page(GoatRouteName.SettingsEnvironmentNew)
    }
}

/** RN thread routes name the machine; the native list rows pass only the thread id. */
private fun threadRefFor(threadId: String, snapshot: WorkspaceSnapshot): GoatThreadRef =
    GoatThreadRef(
        environmentId = snapshot.threads.firstOrNull { it.id == threadId }?.environmentId.orEmpty(),
        threadId = threadId,
    )

@Composable
internal fun TabContentHost(
    selectedTab: WorkspaceTab,
    coreClient: GoatCoreClient,
    tabViewModels: WorkspaceTabViewModels,
    cutoverStateFlow: StateFlow<CutoverMigrationState>,
    onRetryCutover: () -> Unit,
    isPreviewDemoActive: Boolean,
    onTogglePreviewDemo: (() -> Unit)?,
    onOpenPairing: () -> Unit,
    onOpenThread: (String) -> Unit,
    onSelectBot: (BotSummary) -> Unit,
    onSelectLibrarySection: (LibrarySectionId?) -> Unit,
) {
    when (selectedTab) {
        WorkspaceTab.BOTS -> BotsScreen(
            coreClient = coreClient,
            onOpenPairing = onOpenPairing,
            onOpenThread = onOpenThread,
            onSelectBot = onSelectBot,
            viewModel = tabViewModels.bots,
        )

        WorkspaceTab.THREADS -> ThreadsScreen(
            coreClient = coreClient,
            onOpenPairing = onOpenPairing,
            onOpenThread = onOpenThread,
            viewModel = tabViewModels.threads,
        )

        WorkspaceTab.INBOX -> InboxScreen(
            coreClient = coreClient,
            onOpenPairing = onOpenPairing,
            onOpenThread = onOpenThread,
            viewModel = tabViewModels.inbox,
        )

        WorkspaceTab.LIBRARY -> LibraryScreen(
            coreClient = coreClient,
            cutoverStateFlow = cutoverStateFlow,
            onRetryCutover = onRetryCutover,
            onOpenPairing = onOpenPairing,
            isPreviewDemoActive = isPreviewDemoActive,
            onTogglePreviewDemo = onTogglePreviewDemo,
            onSelectSectionCallback = onSelectLibrarySection,
            navigableSections = DEFAULT_NAVIGABLE_LIBRARY_SECTIONS,
            viewModel = tabViewModels.library,
        )
    }
}
