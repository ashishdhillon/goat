package si.goat.mobile.ui.workspace

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.rememberVectorPainter
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import si.goat.mobile.R
import si.goat.mobile.ui.theme.GoatTheme
import si.goat.mobile.ui.theme.GoatTokens
import si.goat.mobile.ui.workspace.chrome.GoatHeaderCircleButton

/**
 * The one top bar of Bots, Threads, Inbox and Library (RN WorkspaceTabHeader.tsx:21-91, iOS
 * WorkspaceTabHeader.swift): a 52dp row with 16dp edges, a 4dp gap and 48dp slots on Android, the account
 * avatar leading, the tab's title centered and one trailing button. No divider under the row (pass-2 U1-24).
 * The title and the trailing button belong to each tab (lane A2: [titleSlot], [trailingAction]).
 * Custom title follows RN apps/mobile/src/features/workspace/BotsTabScreen.tsx:763-774.
 */
@Composable
fun WorkspaceTabHeader(
    title: String,
    accountInitial: String,
    onOpenAccount: () -> Unit,
    trailingAction: (@Composable () -> Unit)? = null,
    subRow: (@Composable () -> Unit)? = null,
    modifier: Modifier = Modifier,
    titleSlot: (@Composable () -> Unit)? = null,
) {
    val colors = GoatTheme.colors
    Column(
        modifier = modifier
            .fillMaxWidth()
            .background(colors.screen)
            .windowInsetsPadding(WindowInsets.statusBars),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .height(GoatTokens.HeaderRowHeight)
                .padding(horizontal = GoatTokens.HeaderEdgePadding),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(GoatTokens.HeaderActionGap),
        ) {
            AccountAvatarButton(initial = accountInitial, onClick = onOpenAccount)
            Box(modifier = Modifier.weight(1f), contentAlignment = Alignment.Center) {
                if (titleSlot != null) {
                    titleSlot()
                } else {
                    // RN WorkspaceTabHeaderTitle (WorkspaceTabHeader.tsx:94-105): 18 semibold, one line.
                    Text(
                        text = title,
                        fontSize = 18.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = colors.foreground,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.semantics { heading() },
                    )
                }
            }
            Box(modifier = Modifier.size(GoatTokens.MinTouchTarget), contentAlignment = Alignment.CenterEnd) {
                if (trailingAction != null) trailingAction() else Spacer(Modifier.size(GoatTokens.MinTouchTarget))
            }
        }
        subRow?.invoke()
    }
}

/**
 * RN `AccountAvatarButton` (AccountMenuPopover.tsx:25-56): a 38dp primary circle with the initial in
 * primary-foreground, flush with the 48dp slot's leading edge, spoken "Account menu".
 */
@Composable
fun AccountAvatarButton(initial: String, onClick: () -> Unit, modifier: Modifier = Modifier) {
    val colors = GoatTheme.colors
    val label = stringResource(R.string.account_menu)
    Box(
        modifier = modifier
            .size(GoatTokens.MinTouchTarget)
            .semantics(mergeDescendants = true) { contentDescription = label }
            .clickable(role = Role.Button, onClick = onClick),
        contentAlignment = Alignment.CenterStart,
    ) {
        Box(
            modifier = Modifier.size(38.dp).background(colors.primary, CircleShape),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                text = initial.trim().take(1).uppercase().ifEmpty { "G" },
                fontSize = 16.sp,
                fontWeight = FontWeight.SemiBold,
                color = colors.onPrimary,
            )
        }
    }
}

/** A header trailing button with a drawable, drawn as the shared circle button. */
@Composable
fun WorkspaceHeaderIconButton(
    iconRes: Int,
    contentDescription: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    GoatHeaderCircleButton(painterResource(iconRes), contentDescription, onClick, modifier)
}

/** A header trailing button with a vector icon, drawn as the shared circle button. */
@Composable
fun WorkspaceHeaderIconButton(
    imageVector: ImageVector,
    contentDescription: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    GoatHeaderCircleButton(rememberVectorPainter(imageVector), contentDescription, onClick, modifier)
}
