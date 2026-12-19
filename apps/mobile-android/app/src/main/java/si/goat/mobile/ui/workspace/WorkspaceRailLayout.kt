package si.goat.mobile.ui.workspace

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.material3.VerticalDivider
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import si.goat.mobile.core.GoatCoreClient
import si.goat.mobile.ui.features.thread.ThreadDetailScreen
import si.goat.mobile.ui.features.thread.ThreadDraftStore
import si.goat.mobile.ui.theme.GoatTheme
import si.goat.mobile.ui.theme.GoatTokens

/**
 * Medium and expanded windows: navigation rail, the tab list, and on expanded the split thread pane. Lane 12H
 * (foldable and tablet) owns this layout; the shell passes the same header and tab panes as on a phone.
 */
@Composable
internal fun AdaptiveRailWorkspace(
    windowLayout: WorkspaceWindowLayout,
    coreClient: GoatCoreClient,
    draftStore: ThreadDraftStore,
    needsYouCount: Int,
    selectedTab: WorkspaceTab,
    selectedThreadId: String?,
    isPreviewDemoActive: Boolean,
    onSelectTab: (WorkspaceTab) -> Unit,
    onCreateNewThread: (() -> Unit)?,
    header: @Composable () -> Unit,
    content: @Composable () -> Unit,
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
            needsYouCount = needsYouCount,
            onSelectTab = onSelectTab,
            onCreateNewThread = onCreateNewThread,
        )
        VerticalDivider(thickness = GoatTokens.BorderWidth, color = colors.divider)
        Column(
            modifier = Modifier
                .weight(if (windowLayout.showsSplitDetailPane) 0.44f else 1f)
                .fillMaxHeight(),
        ) {
            header()
            Box(modifier = Modifier.weight(1f).fillMaxWidth()) { content() }
        }
        if (windowLayout.showsSplitDetailPane) {
            VerticalDivider(thickness = GoatTokens.BorderWidth, color = colors.divider)
            Box(modifier = Modifier.weight(0.56f).fillMaxHeight()) {
                val activeId = selectedThreadId
                if (activeId != null) {
                    ThreadDetailScreen(
                        threadId = activeId,
                        coreClient = coreClient,
                        onNavigateBack = null,
                        draftStore = draftStore,
                        isPreviewDemoActive = isPreviewDemoActive,
                    )
                } else {
                    SplitDetailEmptyPane(onStartThread = onCreateNewThread)
                }
            }
        }
    }
}
