package si.goat.mobile.features.richcontent.media

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import si.goat.mobile.features.richcontent.LocalRichContentScope
import si.goat.mobile.ui.theme.GoatTheme
import si.goat.mobile.ui.theme.GoatTokens
import kotlin.math.min

private val MARKDOWN_IMAGE_CORNER_RADIUS = 10.dp

/**
 * Renders a Markdown image (`![alt](src)`) inside a thread feed or Markdown document.
 *
 * Parity references:
 * - RN `features/threads/thread-feed/useThreadFeedMarkdown.tsx:396-470`
 * - RN `components/markdown/MarkdownImage.tsx` (`ThreadMarkdownImageView`, `ThreadMarkdownImage`)
 * - RN `components/markdown/createMarkdownMediaRenderer.tsx`
 * - RN `components/markdown/markdownImageSize.ts`
 *
 * Loads bytes off-main through [LocalRichContentScope] `host.loadThreadImage`, fits the image using
 * RN's 480dp max-width / 480dp max-height rules and 10dp rounded border, shows RN's loading and
 * failure states (with alt-text fallback), and opens the full message gallery in `ImageLightboxView`
 * on tap. Without a scope, displays the RN link-text fallback with the alt text.
 */
@Composable
fun RichMarkdownImage(
    image: MarkdownImageRef,
    modifier: Modifier = Modifier,
    gallery: List<MarkdownImageRef> = listOf(image),
) {
    val scope = LocalRichContentScope.current
    val colors = GoatTheme.colors
    val fallbackLabel = remember(image) { markdownImageFallbackLabel(image) }

    // With no host scope or threadId, show the RN link-text fallback with the alt text.
    val threadId = scope?.threadId
    if (scope == null || threadId.isNullOrBlank()) {
        SelectionContainer {
            Text(
                text = fallbackLabel,
                style = MaterialTheme.typography.bodyMedium,
                color = colors.link,
                modifier = modifier.semantics { contentDescription = fallbackLabel },
            )
        }
        return
    }

    var retryRevision by remember(scope.environmentId, threadId, image.source) { mutableIntStateOf(0) }
    var loading by remember(scope.environmentId, threadId, image.source) { mutableStateOf(true) }
    var decoded by remember(scope.environmentId, threadId, image.source) {
        mutableStateOf<DecodedMedia?>(null)
    }
    var galleryOpen by remember { mutableStateOf(false) }

    LaunchedEffect(scope.environmentId, threadId, image.source, retryRevision) {
        loading = true
        decoded = loadAndDecodeMedia(
            fallbackName = fallbackLabel,
            fallbackMimeType = if (isSvgImageSource(image.source)) "image/svg+xml" else "image/png",
            load = { scope.host.loadThreadImage(scope.environmentId, threadId, image.source) },
        )
        loading = false
    }

    val shape = RoundedCornerShape(MARKDOWN_IMAGE_CORNER_RADIUS)
    val accessibilityLabel = image.alt.trim().ifEmpty { "Markdown image" }

    BoxWithConstraints(modifier = modifier.fillMaxWidth()) {
        val availableWidthDp = maxWidth.value.coerceAtLeast(1f)
        val placeholderWidthDp = min(availableWidthDp, MARKDOWN_IMAGE_MAX_WIDTH)

        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
            when (val state = decoded) {
                is DecodedMedia.Raster -> {
                    val displaySize = resolveMarkdownImageDisplaySize(
                        sourceWidth = state.bitmap.width.toFloat(),
                        sourceHeight = state.bitmap.height.toFloat(),
                        availableWidth = availableWidthDp,
                    )
                    val frameModifier = if (displaySize != null) {
                        Modifier
                            .width(displaySize.width.dp)
                            .height(displaySize.height.dp)
                    } else {
                        Modifier
                            .width(placeholderWidthDp.dp)
                            .aspectRatio(16f / 9f)
                    }

                    Surface(
                        shape = shape,
                        color = colors.groupedCard,
                        border = BorderStroke(GoatTokens.BorderWidth, colors.border),
                        modifier = frameModifier
                            .heightIn(min = GoatTokens.MinTouchTarget)
                            .widthIn(min = GoatTokens.MinTouchTarget)
                            .clip(shape)
                            .clickable(role = Role.Image) { galleryOpen = true }
                            .semantics { contentDescription = accessibilityLabel },
                    ) {
                        Image(
                            bitmap = state.imageBitmap,
                            contentDescription = null,
                            contentScale = ContentScale.Fit,
                            modifier = Modifier.fillMaxSize(),
                        )
                    }
                }

                is DecodedMedia.Svg -> {
                    val intrinsic = remember(state.xml) { resolveSvgIntrinsicSize(state.xml) }
                    val displaySize = intrinsic?.let {
                        resolveMarkdownImageDisplaySize(it.width, it.height, availableWidthDp)
                    }
                    val frameModifier = if (displaySize != null) {
                        Modifier
                            .width(displaySize.width.dp)
                            .height(displaySize.height.dp)
                    } else {
                        Modifier
                            .width(placeholderWidthDp.dp)
                            .aspectRatio(16f / 9f)
                    }

                    Surface(
                        shape = shape,
                        color = colors.groupedCard,
                        border = BorderStroke(GoatTokens.BorderWidth, colors.border),
                        modifier = frameModifier
                            .heightIn(min = GoatTokens.MinTouchTarget)
                            .widthIn(min = GoatTokens.MinTouchTarget)
                            .clip(shape)
                            .clickable(role = Role.Image) { galleryOpen = true }
                            .semantics { contentDescription = accessibilityLabel },
                    ) {
                        LockedDownSvgView(
                            svgXml = state.xml,
                            contentDescriptionText = accessibilityLabel,
                            modifier = Modifier.fillMaxSize(),
                        )
                    }
                }

                is DecodedMedia.Failed -> {
                    val isRetrying = loading && retryRevision > 0
                    val failureCopy = if (isRetrying) {
                        "Retrying image…"
                    } else {
                        val detail = state.message
                        val base = if (detail != null) "Image unavailable. $detail" else "Image unavailable"
                        "$base · Tap to retry"
                    }

                    Surface(
                        shape = shape,
                        color = colors.groupedCard,
                        border = BorderStroke(GoatTokens.BorderWidth, colors.border),
                        modifier = Modifier
                            .width(placeholderWidthDp.dp)
                            .heightIn(min = GoatTokens.MinTouchTarget)
                            .clip(shape)
                            .clickable(enabled = !isRetrying, role = Role.Button) {
                                retryRevision++
                            }
                            .semantics {
                                contentDescription = "Retry image"
                                stateDescription = failureCopy
                            },
                    ) {
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(horizontal = 12.dp, vertical = 14.dp),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            Text(
                                text = fallbackLabel,
                                style = MaterialTheme.typography.bodyMedium,
                                color = colors.link,
                                textAlign = TextAlign.Center,
                            )
                            Text(
                                text = failureCopy,
                                style = MaterialTheme.typography.bodySmall,
                                color = colors.foregroundMuted,
                                textAlign = TextAlign.Center,
                            )
                        }
                    }
                }

                null -> {
                    Surface(
                        shape = shape,
                        color = colors.groupedCard,
                        border = BorderStroke(GoatTokens.BorderWidth, colors.border),
                        modifier = Modifier
                            .width(placeholderWidthDp.dp)
                            .aspectRatio(16f / 9f)
                            .semantics { contentDescription = "Loading image…" },
                    ) {
                        Column(
                            modifier = Modifier.fillMaxSize(),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterVertically),
                        ) {
                            CircularProgressIndicator(
                                color = colors.foregroundMuted,
                                strokeWidth = 2.dp,
                                modifier = Modifier.size(22.dp),
                            )
                            Text(
                                text = "Loading image…",
                                style = MaterialTheme.typography.bodySmall,
                                color = colors.foregroundMuted,
                            )
                        }
                    }
                }
            }

            if (image.alt.isNotBlank() && decoded !is DecodedMedia.Failed) {
                SelectionContainer {
                    Text(
                        text = image.alt,
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.foregroundMuted,
                    )
                }
            }
        }
    }

    if (galleryOpen) {
        val (dedupedRefs, startIndex) = remember(image, gallery) {
            buildDeduplicatedGallery(
                selected = image,
                gallery = gallery,
                keyOf = { it.source },
            )
        }
        val entries = remember(dedupedRefs, scope.environmentId, threadId) {
            dedupedRefs.map { ref ->
                val label = markdownImageFallbackLabel(ref)
                GalleryEntry(
                    id = "md:${ref.source}",
                    title = ref.alt.ifBlank { ref.title?.ifBlank { null } ?: label },
                    contentDescription = ref.alt.ifBlank { label },
                    mimeType = if (isSvgImageSource(ref.source)) "image/svg+xml" else "image/png",
                    fallbackName = label,
                    load = { scope.host.loadThreadImage(scope.environmentId, threadId, ref.source) },
                )
            }
        }
        val seed = remember(decoded, image.source) {
            decoded?.let { mapOf("md:${image.source}" to it) } ?: emptyMap()
        }
        MediaImageGalleryDialog(
            entries = entries,
            initialIndex = startIndex,
            seedDecoded = seed,
            onDismiss = { galleryOpen = false },
        )
    }
}
