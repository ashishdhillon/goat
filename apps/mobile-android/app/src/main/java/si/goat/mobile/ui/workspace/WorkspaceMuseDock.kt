package si.goat.mobile.ui.workspace

import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.spring
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Add
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import si.goat.mobile.R
import si.goat.mobile.ui.theme.GoatTheme
import si.goat.mobile.ui.theme.GoatTokens
import si.goat.mobile.ui.workspace.chrome.GoatFloatingSurface
import si.goat.mobile.ui.workspace.chrome.GoatSelectedPill

/**
 * RN `WorkspaceMuseDock` (WorkspaceMuseDock.tsx:143-311), the phone's floating dock, in the native iOS app's
 * shape (WorkspaceShellView.swift:153-256): a floating card, rounded 28 with the composer row and 30 without,
 * 7dp inside, 14dp from the sides and max(navigation bar, 12dp) from the bottom. Bots and Threads show the
 * composer capsule above the four tabs; the selected tab sits on a capsule that slides between slots.
 * [selectedTab] is null while Settings is open (no tab selected, :89-91). The caller hides the dock while the
 * keyboard is up (:143).
 */
@Composable
fun WorkspaceMuseDock(
    selectedTab: WorkspaceTab?,
    needsYouCount: Int,
    composer: DockComposer?,
    onComposer: () -> Unit,
    onSelectTab: (WorkspaceTab) -> Unit,
    modifier: Modifier = Modifier,
) {
    val bottomInset = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()
    val radius = if (composer != null) 28.dp else 30.dp
    GoatFloatingSurface(
        shape = RoundedCornerShape(radius),
        modifier = modifier
            .fillMaxWidth()
            .padding(start = 14.dp, end = 14.dp, bottom = maxOf(bottomInset, 12.dp)),
    ) {
        Column(
            modifier = Modifier.padding(7.dp),
            verticalArrangement = Arrangement.spacedBy(if (composer != null) 6.dp else 0.dp),
        ) {
            if (composer != null) DockComposerPill(composer, onComposer)
            DockTabRow(selectedTab, needsYouCount, onSelectTab)
        }
    }
}

@Composable
private fun DockComposerPill(composer: DockComposer, onClick: () -> Unit) {
    val colors = GoatTheme.colors
    val label = stringResource(
        when (composer) {
            DockComposer.MESSAGE_GOAT -> R.string.muse_message_goat
            DockComposer.NEW_THREAD -> R.string.action_new_thread
            DockComposer.NEW_TERMINAL -> R.string.muse_new_terminal
        },
    )
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = GoatTokens.MinTouchTarget)
            .background(colors.screen.copy(alpha = if (colors.isDark) 0.42f else 0.55f), CircleShape)
            .border(BorderStroke(GoatTokens.BorderWidth, colors.border), CircleShape)
            .clickable(role = Role.Button, onClick = onClick)
            .clearAndSetSemantics { contentDescription = label }
            .padding(horizontal = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Box(Modifier.size(24.dp), contentAlignment = Alignment.Center) {
            Icon(Icons.Rounded.Add, contentDescription = null, tint = colors.foreground, modifier = Modifier.size(17.dp))
        }
        Text(
            text = label,
            fontSize = 15.sp,
            color = colors.foregroundMuted,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f),
        )
    }
}

@Composable
private fun DockTabRow(selectedTab: WorkspaceTab?, needsYouCount: Int, onSelectTab: (WorkspaceTab) -> Unit) {
    val tabs = WorkspaceTab.FIXED_ORDER
    BoxWithConstraints(Modifier.fillMaxWidth()) {
        val slot = maxWidth / tabs.size
        val index = tabs.indexOf(selectedTab)
        val pillOffset by animateDpAsState(
            targetValue = slot * index.coerceAtLeast(0),
            animationSpec = spring(dampingRatio = 0.86f, stiffness = 700f),
            label = "dock-pill",
        )
        // The pill sits under the tabs, as tall as the row.
        Box(Modifier.fillMaxWidth().height(IntrinsicSize.Min)) {
            if (index >= 0) GoatSelectedPill(Modifier.offset(x = pillOffset).width(slot).fillMaxHeight())
            Row(Modifier.fillMaxWidth().heightIn(min = GoatTokens.MinTouchTarget)) {
                tabs.forEach { tab -> DockTab(tab, tab == selectedTab, needsYouCount, onSelectTab, Modifier.weight(1f)) }
            }
        }
    }
}

@Composable
private fun DockTab(
    tab: WorkspaceTab,
    selected: Boolean,
    needsYouCount: Int,
    onSelectTab: (WorkspaceTab) -> Unit,
    modifier: Modifier,
) {
    val colors = GoatTheme.colors
    val label = stringResource(tab.labelRes)
    val showsDot = tab.showsAttentionBadge(needsYouCount)
    // RN speaks the Inbox tab with its waiting count; the dot itself is silent (WorkspaceMuseDock.tsx:254-261).
    val spoken = if (showsDot) stringResource(R.string.muse_tab_waiting, label, needsYouCount) else label
    val tint = if (selected) colors.foreground else colors.foregroundMuted
    Column(
        modifier = modifier
            .heightIn(min = GoatTokens.MinTouchTarget)
            .selectable(selected = selected, role = Role.Tab, onClick = { if (!selected) onSelectTab(tab) })
            .clearAndSetSemantics { contentDescription = spoken }
            .padding(vertical = 4.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(2.dp, Alignment.CenterVertically),
    ) {
        Box {
            Icon(painterResource(tab.iconRes), contentDescription = null, tint = tint, modifier = Modifier.size(20.dp))
            if (showsDot) {
                Box(
                    Modifier
                        .align(Alignment.TopEnd)
                        .offset(x = 8.dp, y = (-4).dp)
                        .size(8.dp)
                        .background(colors.attention, CircleShape),
                )
            }
        }
        Text(
            text = label,
            fontSize = 12.sp,
            fontWeight = if (selected) FontWeight.Medium else FontWeight.Normal,
            color = tint,
            maxLines = 1,
        )
    }
}
