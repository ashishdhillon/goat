package si.goat.mobile.features.richcontent.media

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color as AndroidColor
import android.net.Uri
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChanged
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.CancellationException
import si.goat.mobile.ui.theme.GoatTheme
import si.goat.mobile.ui.theme.GoatTokens
import java.io.IOException
import kotlin.math.roundToInt

private data class RenderedPdfPage(
    val imageBitmap: ImageBitmap,
    val pageWidthPt: Int,
    val pageHeightPt: Int,
    val displayAspectRatio: Float,
    val links: List<PdfPageLink>,
)

@Composable
internal fun PdfZoomablePageList(
    session: PdfSession,
    sourceUri: String?,
    initialPage: Int,
    onRenderError: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val colors = GoatTheme.colors
    var zoomScale by remember(session) { mutableFloatStateOf(PDF_MIN_ZOOM) }
    var panOffsetX by remember(session) { mutableFloatStateOf(0f) }
    var panOffsetY by remember(session) { mutableFloatStateOf(0f) }
    var viewportSize by remember { mutableStateOf(IntSize.Zero) }
    val listState = remember(session, initialPage) {
        LazyListState(
            firstVisibleItemIndex = pdfInitialPageIndex(
                initialPage = initialPage,
                pageCount = session.pageCount,
            ),
        )
    }

    val toggleZoom: () -> Unit = {
        val nextScale = togglePdfZoom(zoomScale)
        zoomScale = nextScale
        if (!isPdfZoomed(nextScale)) {
            panOffsetX = 0f
            panOffsetY = 0f
        } else {
            val (cx, cy) = clampPdfPanOffset(
                offsetX = panOffsetX,
                offsetY = panOffsetY,
                scale = nextScale,
                viewportWidthPx = viewportSize.width.toFloat(),
                viewportHeightPx = viewportSize.height.toFloat(),
            )
            panOffsetX = cx
            panOffsetY = cy
        }
    }

    val zoomStateDescription = if (isPdfZoomed(zoomScale)) {
        "Zoomed ${(zoomScale * 100).roundToInt()} percent"
    } else {
        "Default zoom"
    }

    Box(
        modifier = modifier
            .fillMaxSize()
            .background(colors.screen)
            .clipToBounds()
            .onSizeChanged { size ->
                viewportSize = size
                val (cx, cy) = clampPdfPanOffset(
                    offsetX = panOffsetX,
                    offsetY = panOffsetY,
                    scale = zoomScale,
                    viewportWidthPx = size.width.toFloat(),
                    viewportHeightPx = size.height.toFloat(),
                )
                panOffsetX = cx
                panOffsetY = cy
            }
            .semantics {
                stateDescription = zoomStateDescription
                customActions = listOf(
                    CustomAccessibilityAction(
                        label = if (isPdfZoomed(zoomScale)) "Reset zoom" else "Zoom in",
                    ) {
                        toggleZoom()
                        true
                    },
                )
            }
            .pointerInput(session) {
                detectTapGestures(onDoubleTap = { toggleZoom() })
            }
            .pointerInput(session) {
                val touchSlop = viewConfiguration.touchSlop
                awaitEachGesture {
                    awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                    var pastTouchSlop = false
                    var cumulativePan = Offset.Zero
                    do {
                        val event = awaitPointerEvent(PointerEventPass.Initial)
                        val pressedCount = event.changes.count { it.pressed }
                        if (pressedCount == 0) break
                        val zoomChange = event.calculateZoom()
                        val panChange = event.calculatePan()
                        if (!pastTouchSlop) {
                            cumulativePan += panChange
                            if (pressedCount >= 2 || cumulativePan.getDistance() > touchSlop) {
                                pastTouchSlop = true
                            }
                        }
                        if (!pastTouchSlop) continue

                        if (pressedCount >= 2) {
                            val nextScale = clampPdfZoom(zoomScale * zoomChange)
                            val (cx, cy) = clampPdfPanOffset(
                                offsetX = panOffsetX + panChange.x,
                                offsetY = panOffsetY + panChange.y,
                                scale = nextScale,
                                viewportWidthPx = viewportSize.width.toFloat(),
                                viewportHeightPx = viewportSize.height.toFloat(),
                            )
                            zoomScale = nextScale
                            panOffsetX = cx
                            panOffsetY = cy
                            event.changes.forEach { if (it.positionChanged()) it.consume() }
                        } else if (isPdfZoomed(zoomScale) && panChange != Offset.Zero) {
                            val updated = applyPdfPanDelta(
                                currentOffsetX = panOffsetX,
                                currentOffsetY = panOffsetY,
                                deltaX = panChange.x,
                                deltaY = panChange.y,
                                scale = zoomScale,
                                viewportWidthPx = viewportSize.width.toFloat(),
                                viewportHeightPx = viewportSize.height.toFloat(),
                            )
                            panOffsetX = updated.offsetX
                            panOffsetY = updated.offsetY
                            if (updated.shouldConsumeGesture) {
                                event.changes.forEach { if (it.positionChanged()) it.consume() }
                            }
                        }
                    } while (event.changes.any { it.pressed })
                }
            },
    ) {
        LazyColumn(
            state = listState,
            modifier = Modifier
                .fillMaxSize()
                .graphicsLayer {
                    scaleX = zoomScale
                    scaleY = zoomScale
                    translationX = panOffsetX
                    translationY = panOffsetY
                },
            contentPadding = PaddingValues(12.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            items(count = session.pageCount, key = { index -> index }) { pageIndex ->
                PdfPageCard(
                    session = session,
                    pageIndex = pageIndex,
                    totalPages = session.pageCount,
                    sourceUri = sourceUri,
                    onToggleZoom = toggleZoom,
                    onRenderError = onRenderError,
                )
            }
        }
    }
}

@Composable
private fun PdfPageCard(
    session: PdfSession,
    pageIndex: Int,
    totalPages: Int,
    sourceUri: String?,
    onToggleZoom: () -> Unit,
    onRenderError: () -> Unit,
) {
    val context = LocalContext.current
    val colors = GoatTheme.colors
    var renderedPage by remember(session, pageIndex) { mutableStateOf<RenderedPdfPage?>(null) }
    var imageSize by remember(session, pageIndex) { mutableStateOf(IntSize.Zero) }

    LaunchedEffect(session, pageIndex) {
        val screenWidthPx = context.resources.displayMetrics.widthPixels.coerceAtLeast(1)
        val maxSidePx = minOf(screenWidthPx * 2, PDF_RENDER_MAX_SIDE_PX)
        val result = try {
            session.withPage(pageIndex) { page ->
                val pageW = page.width.coerceAtLeast(1)
                val pageH = page.height.coerceAtLeast(1)
                val dims = computePdfPageRenderDimensions(
                    pageWidthPt = pageW,
                    pageHeightPt = pageH,
                    maxWidthPx = maxSidePx,
                    maxHeightPx = maxSidePx,
                )
                val bitmap = Bitmap.createBitmap(dims.widthPx, dims.heightPx, Bitmap.Config.ARGB_8888)
                try {
                    Canvas(bitmap).drawColor(AndroidColor.WHITE)
                    page.renderToBitmap(bitmap)
                    val links = page.extractLinks()
                    RenderedPdfPage(
                        imageBitmap = bitmap.asImageBitmap(),
                        pageWidthPt = pageW,
                        pageHeightPt = pageH,
                        displayAspectRatio = dims.aspectRatio.coerceIn(0.25f, 4f),
                        links = links,
                    )
                } catch (cause: Throwable) {
                    bitmap.recycle()
                    throw cause
                }
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: OutOfMemoryError) {
            onRenderError()
            null
        } catch (_: IllegalStateException) {
            onRenderError()
            null
        } catch (_: IOException) {
            onRenderError()
            null
        } catch (_: Throwable) {
            onRenderError()
            null
        }
        if (result != null) {
            renderedPage = result
        }
    }

    Surface(
        shape = RoundedCornerShape(8.dp),
        color = colors.card,
        border = BorderStroke(GoatTokens.BorderWidth, colors.border),
        modifier = Modifier
            .fillMaxWidth()
            .semantics { contentDescription = "Page ${pageIndex + 1} of $totalPages" },
    ) {
        val activePage = renderedPage
        if (activePage != null) {
            Image(
                bitmap = activePage.imageBitmap,
                contentDescription = "Page ${pageIndex + 1} of $totalPages",
                contentScale = ContentScale.Fit,
                modifier = Modifier
                    .fillMaxWidth()
                    .aspectRatio(activePage.displayAspectRatio)
                    .onSizeChanged { imageSize = it }
                    .pointerInput(activePage, sourceUri) {
                        detectTapGestures(
                            onDoubleTap = { onToggleZoom() },
                            onTap = if (activePage.links.isNotEmpty()) {
                                { tapOffset ->
                                    val point = mapTapToPdfPagePoint(
                                        tapX = tapOffset.x,
                                        tapY = tapOffset.y,
                                        containerWidthPx = imageSize.width.toFloat(),
                                        containerHeightPx = imageSize.height.toFloat(),
                                        pageWidthPt = activePage.pageWidthPt,
                                        pageHeightPt = activePage.pageHeightPt,
                                    )
                                    val hit = point?.let { findPdfLinkAtPoint(it, activePage.links) }
                                    val resolved = hit?.let { pdfLinkUrl(it.uri, sourceUri) }
                                    if (resolved != null) {
                                        tryOpenExternalPdfUrl(context, resolved)
                                    }
                                }
                            } else {
                                null
                            },
                        )
                    },
            )
        } else {
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .aspectRatio(0.77f),
                contentAlignment = Alignment.Center,
            ) {
                CircularProgressIndicator(
                    color = colors.foregroundMuted,
                    strokeWidth = 2.dp,
                    modifier = Modifier.size(22.dp),
                )
            }
        }
    }
}

private fun tryOpenExternalPdfUrl(context: Context, url: String): Boolean {
    return runCatching {
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
            addCategory(Intent.CATEGORY_BROWSABLE)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(intent)
        true
    }.getOrDefault(false)
}
