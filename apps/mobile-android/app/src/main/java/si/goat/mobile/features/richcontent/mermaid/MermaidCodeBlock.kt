package si.goat.mobile.features.richcontent.mermaid

import android.graphics.Bitmap
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.AccountTree
import androidx.compose.material.icons.outlined.Code
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.drawIntoCanvas
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import si.goat.mobile.features.mediaviewer.ImageLightboxView
import si.goat.mobile.features.mediaviewer.LightboxImageItem
import si.goat.mobile.features.mediaviewer.LightboxImageSource
import si.goat.mobile.features.richcontent.RichContentSharing
import si.goat.mobile.features.richcontent.code.CodeBlockFrame
import si.goat.mobile.features.richcontent.code.CodeBlockHeaderButton
import si.goat.mobile.ui.theme.GoatTheme
import si.goat.mobile.ui.theme.GoatTokens
import java.io.ByteArrayOutputStream
import kotlin.math.min

private val ContentPadding = 12.dp

/**
 * Offline Mermaid diagram renderer porting RN `apps/mobile/src/native/MermaidCodeBlock.tsx`
 * using the iOS trunk offline parser/layout and Compose Canvas vector rendering.
 *
 * - Frame header label: `"Mermaid"`.
 * - Header buttons: `"Show code"` / `"Show diagram"` (only when the diagram rendered) and `"Copy code"`.
 * - Error state: `"Unable to render diagram: {message}"` above selectable monospace source.
 * - Diagram scales to width keeping its aspect ratio; tapping renders a 3072px longest-side Bitmap
 *   on the code block background and opens [ImageLightboxView] in a full-screen [Dialog].
 */
@Composable
fun MermaidCodeBlock(
    code: String,
    modifier: Modifier = Modifier,
) {
    val colors = GoatTheme.colors
    val context = LocalContext.current
    val haptic = LocalHapticFeedback.current
    val theme = remember(colors) { MermaidThemePalette.from(colors) }

    val parseResult = remember(code) { MermaidParser.parse(code) }
    val layout = remember(parseResult) {
        when (parseResult) {
            is MermaidParseResult.Ready -> MermaidLayoutEngine.layout(parseResult.diagram)
            is MermaidParseResult.Error -> null
        }
    }

    var showCode by remember(code) { mutableStateOf(false) }
    var expandedBitmap by remember { mutableStateOf<Bitmap?>(null) }

    CodeBlockFrame(
        label = "Mermaid",
        modifier = modifier,
        actions = {
            if (layout != null) {
                CodeBlockHeaderButton(
                    icon = if (showCode) Icons.Outlined.AccountTree else Icons.Outlined.Code,
                    label = if (showCode) "Show diagram" else "Show code",
                    onClick = { showCode = !showCode },
                )
            }
            CodeBlockHeaderButton(
                icon = Icons.Outlined.ContentCopy,
                label = "Copy code",
                onClick = {
                    RichContentSharing.copyText(context, code, label = "Mermaid")
                    haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                },
            )
        },
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(ContentPadding),
        ) {
            if (parseResult is MermaidParseResult.Error) {
                Text(
                    text = "Unable to render diagram: ${parseResult.message}",
                    style = MaterialTheme.typography.labelSmall,
                    color = colors.foregroundMuted,
                    modifier = Modifier.padding(bottom = 8.dp),
                )
            }

            if (layout != null && !showCode) {
                val aspectRatio = (layout.width / layout.height).coerceIn(0.2f, 5f)
                Box(
                    modifier = Modifier.fillMaxWidth(),
                    contentAlignment = Alignment.Center,
                ) {
                    Canvas(
                        modifier = Modifier
                            .widthIn(max = layout.width.dp)
                            .fillMaxWidth()
                            .aspectRatio(aspectRatio)
                            .clickable(
                                role = Role.Button,
                                onClickLabel = "Opens the diagram full screen",
                                onClick = {
                                    haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                                    expandedBitmap = renderMermaidToBitmap(
                                        layout = layout,
                                        theme = theme,
                                        longestSidePx = MERMAID_EXPORT_LONGEST_SIDE_PX,
                                    )
                                },
                            )
                            .semantics {
                                contentDescription = "Mermaid diagram"
                                role = Role.Button
                            },
                    ) {
                        val scale = min(size.width / layout.width, size.height / layout.height)
                        val offsetX = (size.width - layout.width * scale) / 2f
                        val offsetY = (size.height - layout.height * scale) / 2f
                        drawIntoCanvas { canvas ->
                            val native = canvas.nativeCanvas
                            native.save()
                            native.translate(offsetX, offsetY)
                            native.scale(scale, scale)
                            drawMermaidLayout(native, layout, theme)
                            native.restore()
                        }
                    }
                }
            } else {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .horizontalScroll(rememberScrollState()),
                ) {
                    SelectionContainer {
                        Text(
                            text = code,
                            style = GoatTokens.MonoStyle.copy(color = colors.foreground),
                            softWrap = false,
                        )
                    }
                }
            }
        }
    }

    val activeBitmap = expandedBitmap
    if (activeBitmap != null) {
        val lightboxItem = remember(activeBitmap) {
            LightboxImageItem(
                id = "mermaid-${code.hashCode()}",
                title = "Mermaid diagram",
                contentDescription = "Mermaid diagram",
                mimeType = "image/png",
                source = LightboxImageSource.BitmapSource(activeBitmap.asImageBitmap()),
            )
        }
        Dialog(
            onDismissRequest = { expandedBitmap = null },
            properties = DialogProperties(
                usePlatformDefaultWidth = false,
                decorFitsSystemWindows = false,
            ),
        ) {
            ImageLightboxView(
                images = listOf(lightboxItem),
                onDismiss = { expandedBitmap = null },
                onShare = {
                    val stream = ByteArrayOutputStream()
                    if (activeBitmap.compress(Bitmap.CompressFormat.PNG, 100, stream)) {
                        RichContentSharing.shareBytes(
                            context = context,
                            fileName = "Mermaid diagram.png",
                            mimeType = "image/png",
                            bytes = stream.toByteArray(),
                        )
                    }
                },
            )
        }
    }
}
