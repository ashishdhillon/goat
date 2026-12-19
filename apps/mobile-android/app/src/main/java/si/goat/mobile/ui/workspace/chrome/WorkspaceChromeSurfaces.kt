package si.goat.mobile.ui.workspace.chrome

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Icon
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.painter.Painter
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import si.goat.mobile.ui.theme.GoatColorTokens
import si.goat.mobile.ui.theme.GoatTheme
import si.goat.mobile.ui.theme.GoatTokens

/**
 * The floating workspace chrome, one place to restyle it (lane A4 owns the shared look). Shapes follow the
 * native iOS app's `WorkspaceGlassChrome` fallback (`apps/mobile-ios/Sources/Features/Workspace/
 * WorkspaceGlassChrome.swift`): a theme tint, a hairline border, a thin top highlight and RN `GlassSurface`'s
 * shadow (radius 16, y 8, 0.08 light / 0.36 dark). Used by the dock, the account menu and the header circle
 * buttons; lists, cards and settings stay opaque.
 */
object WorkspaceChrome {
    /**
     * Fill of the floating chrome. iOS lays card at 0.74 / 0.72 over a frosted material, which blurs what scrolls
     * underneath. Android has no cheap backdrop blur, and any translucency without it lets the text under the dock
     * and the account menu show through (captures at 0.94 still did). RN's Android `GlassSurface` falls back to an
     * opaque backdrop (GlassSurface.tsx:135-160) and DESIGN.md keeps default overlays opaque, so the fill is the
     * opaque card; shape, hairline, highlight and shadow stay the iOS ones.
     */
    fun tint(colors: GoatColorTokens): Color = colors.card

    fun shadowColor(colors: GoatColorTokens): Color = Color.Black.copy(alpha = if (colors.isDark) 0.36f else 0.08f)

    /** Thin rim, brighter along the top edge. */
    fun highlight(colors: GoatColorTokens): Brush = Brush.verticalGradient(
        listOf(
            Color.White.copy(alpha = if (colors.isDark) 0.22f else 0.9f),
            Color.White.copy(alpha = if (colors.isDark) 0.04f else 0.25f),
        ),
    )

    /** RN `bg-backdrop`: black at 0.22 light / 0.48 dark. */
    fun backdrop(colors: GoatColorTokens): Color = Color.Black.copy(alpha = if (colors.isDark) 0.48f else 0.22f)
}

/** A floating chrome surface: tint, hairline border, top highlight and the L3 shadow when [elevated]. */
fun Modifier.goatFloatingSurface(colors: GoatColorTokens, shape: Shape, elevated: Boolean = true): Modifier = this
    .then(
        if (elevated) {
            Modifier.shadow(
                elevation = 12.dp,
                shape = shape,
                ambientColor = WorkspaceChrome.shadowColor(colors),
                spotColor = WorkspaceChrome.shadowColor(colors),
            )
        } else {
            Modifier
        },
    )
    .clip(shape)
    .background(WorkspaceChrome.tint(colors), shape)
    .border(BorderStroke(GoatTokens.BorderWidth, colors.border.copy(alpha = 0.85f)), shape)
    .border(BorderStroke(0.75.dp, WorkspaceChrome.highlight(colors)), shape)

@Composable
fun GoatFloatingSurface(
    shape: Shape,
    modifier: Modifier = Modifier,
    elevated: Boolean = true,
    content: @Composable BoxScope.() -> Unit,
) {
    Box(modifier = modifier.goatFloatingSurface(GoatTheme.colors, shape, elevated), content = content)
}

/** The selected-tab capsule of the dock (iOS `muse-dock-active-pill`): selection fill, highlight and a soft shadow. */
@Composable
fun GoatSelectedPill(modifier: Modifier = Modifier) {
    val colors = GoatTheme.colors
    Box(
        modifier = modifier
            .shadow(
                elevation = 2.dp,
                shape = CircleShape,
                ambientColor = Color.Black.copy(alpha = if (colors.isDark) 0.28f else 0.08f),
                spotColor = Color.Black.copy(alpha = if (colors.isDark) 0.28f else 0.08f),
            )
            .background(colors.navSelectedIndicator, CircleShape)
            .border(BorderStroke(0.75.dp, WorkspaceChrome.highlight(colors)), CircleShape),
    )
}

/**
 * A tab header's trailing button: a 38dp floating circle with an 18dp icon in the 48dp slot, flush with the
 * row's trailing edge (RN `WorkspaceTabHeaderButton`, WorkspaceTabHeader.tsx:107-128; iOS header circle).
 */
@Composable
fun GoatHeaderCircleButton(
    icon: Painter,
    contentDescription: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = GoatTheme.colors
    Box(
        modifier = modifier
            .size(GoatTokens.MinTouchTarget)
            .semantics(mergeDescendants = true) { this.contentDescription = contentDescription }
            .clickable(role = Role.Button, onClick = onClick),
        contentAlignment = Alignment.CenterEnd,
    ) {
        GoatFloatingSurface(shape = CircleShape, elevated = false, modifier = Modifier.size(38.dp)) {
            Icon(
                painter = icon,
                contentDescription = null,
                tint = colors.foreground,
                modifier = Modifier.align(Alignment.Center).size(18.dp),
            )
        }
    }
}

/** A full-window dimmed backdrop that closes what it sits under; announced as a button with [label]. */
@Composable
fun GoatChromeBackdrop(label: String, onDismiss: () -> Unit, modifier: Modifier = Modifier) {
    val colors = GoatTheme.colors
    Box(
        modifier = modifier
            .fillMaxSize()
            .background(WorkspaceChrome.backdrop(colors))
            .semantics {
                contentDescription = label
                role = Role.Button
                onClick { onDismiss(); true }
            }
            .pointerInput(onDismiss) { detectTapGestures(onTap = { onDismiss() }) },
    )
}
