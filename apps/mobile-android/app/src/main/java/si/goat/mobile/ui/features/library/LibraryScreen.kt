package si.goat.mobile.ui.features.library

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.StateFlow
import si.goat.mobile.CutoverMigrationState
import si.goat.mobile.core.CoreConnectionState
import si.goat.mobile.core.GoatCoreClient
import si.goat.mobile.core.LibrarySectionId
import si.goat.mobile.features.gitwrite.M4BRoute
import si.goat.mobile.features.gitwrite.M4BRouteRegistry
import si.goat.mobile.features.settings.M4CRoute
import si.goat.mobile.features.settings.M4CRouteRegistry
import si.goat.mobile.ui.components.GoatFeedbackBanner
import si.goat.mobile.ui.theme.GoatTheme
import si.goat.mobile.ui.theme.GoatTokens
import si.goat.mobile.ui.workspace.M4ARoute
import si.goat.mobile.ui.workspace.M4ARouteRegistry

@Composable
fun LibraryScreen(
    coreClient: GoatCoreClient,
    cutoverStateFlow: StateFlow<CutoverMigrationState>,
    onRetryCutover: () -> Unit,
    onOpenPairing: () -> Unit,
    isPreviewDemoActive: Boolean = false,
    onTogglePreviewDemo: (() -> Unit)? = null,
    selectedSectionOverride: LibrarySectionId? = null,
    onSelectSectionCallback: ((LibrarySectionId?) -> Unit)? = null,
    onOpenM4ARoute: ((M4ARoute) -> Unit)? = null,
    onOpenM4BRoute: ((M4BRoute) -> Unit)? = null,
    onOpenM4CRoute: ((M4CRoute) -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val vmScope = remember(coreClient, cutoverStateFlow, isPreviewDemoActive) {
        CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    }
    DisposableEffect(vmScope) {
        onDispose { vmScope.cancel() }
    }
    val viewModel = remember(coreClient, cutoverStateFlow, isPreviewDemoActive, vmScope) {
        LibraryViewModel(
            coreClient = coreClient,
            cutoverStateFlow = cutoverStateFlow,
            onRetryCutover = onRetryCutover,
            isPreviewDemoActive = isPreviewDemoActive,
            scope = vmScope,
        )
    }
    val state by viewModel.uiState.collectAsStateWithLifecycle()
    val colors = GoatTheme.colors
    val effectiveSelectedSection = if (onSelectSectionCallback != null) {
        selectedSectionOverride
    } else {
        state.selectedSection
    }

    if (state.confirmClearCacheVisible) {
        ConfirmClearCacheDialog(
            onConfirm = viewModel::confirmClearVolatileCache,
            onDismiss = viewModel::dismissClearVolatileCache,
        )
    }

    LazyColumn(
        modifier = modifier
            .fillMaxSize()
            .background(colors.screen),
        contentPadding = PaddingValues(16.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        if (state.feedbackMessage != null) {
            item(key = "library-feedback", contentType = "feedback") {
                GoatFeedbackBanner(
                    message = state.feedbackMessage.orEmpty(),
                    onDismiss = viewModel::dismissFeedback,
                )
            }
        }

        if (state.connectionState is CoreConnectionState.Unbound) {
            item(key = "library-unbound-notice", contentType = "notice") {
                Surface(
                    onClick = onOpenPairing,
                    shape = RoundedCornerShape(GoatTokens.CardRadius),
                    color = colors.groupedCard,
                    border = BorderStroke(GoatTokens.BorderWidth, colors.border),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Column(
                        modifier = Modifier.padding(16.dp),
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        Text(
                            text = "Unbound core runtime",
                            style = MaterialTheme.typography.titleMedium,
                            color = colors.foreground,
                        )
                        Text(
                            text = (state.connectionState as CoreConnectionState.Unbound).reason,
                            style = MaterialTheme.typography.bodySmall,
                            color = colors.foregroundMuted,
                        )
                    }
                }
            }
        }

        item(key = "header-library", contentType = "section-header") {
            LibrarySectionHeader("Workspace library")
        }

        items(
            items = state.librarySections,
            key = { section -> "library:${section.id.name}" },
            contentType = { "library-section" },
        ) { section ->
            LibrarySectionCard(
                section = section,
                selected = section.id == effectiveSelectedSection,
                onClick = {
                    val next = if (effectiveSelectedSection == section.id) null else section.id
                    if (onSelectSectionCallback != null) {
                        onSelectSectionCallback(next)
                    } else {
                        viewModel.selectSection(section.id)
                    }
                },
            )
        }

        if (onOpenM4ARoute != null) {
            item(key = "header-m4a", contentType = "section-header") {
                LibrarySectionHeader("Developer surfaces")
            }
            items(
                items = M4ARouteRegistry.allRoutes,
                key = { route -> "m4a:${route.slug}" },
                contentType = { "route-row" },
            ) { route ->
                LibraryRouteActionCard(
                    title = route.title,
                    subtitle = route.subtitle,
                    onClick = { onOpenM4ARoute(route) },
                )
            }
        }

        if (onOpenM4BRoute != null) {
            item(key = "header-m4b", contentType = "section-header") {
                LibrarySectionHeader("Workspace tools")
            }
            items(
                items = M4BRouteRegistry.allRoutes,
                key = { route -> "m4b:${route.domainKey}" },
                contentType = { "route-row" },
            ) { route ->
                LibraryRouteActionCard(
                    title = route.title,
                    subtitle = route.subtitle,
                    onClick = { onOpenM4BRoute(route) },
                )
            }
        }

        if (onOpenM4CRoute != null) {
            item(key = "header-m4c", contentType = "section-header") {
                LibrarySectionHeader("Operations & diagnostics")
            }
            items(
                items = M4CRouteRegistry.allRoutes,
                key = { route -> "m4c:${route.slug}" },
                contentType = { "route-row" },
            ) { route ->
                LibraryRouteActionCard(
                    title = route.title,
                    subtitle = route.canonicalPath,
                    onClick = { onOpenM4CRoute(route) },
                )
            }
        }

        item(key = "header-machines", contentType = "section-header") {
            LibrarySectionHeader("Connected machines")
        }
        item(key = "card-machines", contentType = "machines-card") {
            ConnectedMachinesCard(
                hosts = state.hosts,
                onSwitchHost = viewModel::switchHost,
                onDisconnectHost = viewModel::disconnectHost,
                onRemoveHost = viewModel::removeHost,
                onOpenPairing = onOpenPairing,
            )
        }

        item(key = "header-privacy", contentType = "section-header") {
            LibrarySectionHeader("Notifications")
        }
        item(key = "card-privacy", contentType = "privacy-card") {
            NotificationPrivacyCard(
                selectedMode = state.preferences.notificationPrivacy,
                onSelectMode = viewModel::setNotificationPrivacy,
            )
        }

        item(key = "header-appearance", contentType = "section-header") {
            LibrarySectionHeader("Appearance")
        }
        item(key = "card-appearance", contentType = "appearance-card") {
            AppearanceCard(
                themeMode = state.preferences.themeMode,
                dynamicColorEnabled = state.preferences.dynamicColorEnabled,
                onSelectTheme = viewModel::setThemeMode,
                onToggleDynamicColor = viewModel::setDynamicColor,
            )
        }

        item(key = "header-diagnostics", contentType = "section-header") {
            LibrarySectionHeader("Storage & diagnostics")
        }
        item(key = "card-diagnostics", contentType = "diagnostics-card") {
            StorageAndDiagnosticsCard(
                state = state,
                onRequestClearCache = viewModel::requestClearVolatileCache,
                onRetryCutover = viewModel::retryCutover,
                onTogglePreviewDemo = onTogglePreviewDemo,
            )
        }
    }
}

@Composable
private fun LibraryRouteActionCard(
    title: String,
    subtitle: String,
    onClick: () -> Unit,
) {
    val colors = GoatTheme.colors
    Surface(
        onClick = onClick,
        shape = RoundedCornerShape(GoatTokens.CardRadius),
        color = colors.card,
        border = BorderStroke(GoatTokens.BorderWidth, colors.border),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Text(
                text = title,
                style = MaterialTheme.typography.titleMedium,
                color = colors.foreground,
            )
            Text(
                text = subtitle,
                style = MaterialTheme.typography.bodySmall,
                color = colors.foregroundMuted,
            )
        }
    }
}
