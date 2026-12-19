package si.goat.mobile.features.richcontent.media

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color as AndroidColor
import android.graphics.pdf.PdfRenderer
import android.os.ParcelFileDescriptor
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Share
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import si.goat.mobile.core.HostCallResult
import si.goat.mobile.core.HostMediaPayload
import si.goat.mobile.features.richcontent.RichContentSharing
import si.goat.mobile.ui.theme.GoatTheme
import si.goat.mobile.ui.theme.GoatTokens
import java.io.File
import java.util.UUID
import kotlin.math.roundToInt

private const val PDF_CACHE_FOLDER = "rich-content-pdf"
private const val PDF_RENDER_MAX_WIDTH_PX = 1440
private const val PDF_RENDER_MAX_HEIGHT_PX = 2880

private class PdfRendererHandle(
    val file: File,
    val descriptor: ParcelFileDescriptor,
    val renderer: PdfRenderer,
    val pageCount: Int,
) {
    val mutex = Mutex()
    @Volatile
    var closed: Boolean = false

    fun close() {
        closed = true
        runCatching { renderer.close() }
        runCatching { descriptor.close() }
        runCatching { file.delete() }
    }
}

/**
 * Full-screen PDF preview dialog (`components/FilePreview.tsx:20-53`, `components/PdfPreview.android.tsx`).
 */
@Composable
internal fun PdfPreviewDialog(
    title: String,
    loadBytes: suspend () -> HostCallResult<HostMediaPayload>,
    onDismiss: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val colors = GoatTheme.colors
    var retryTick by remember { mutableIntStateOf(0) }
    var loading by remember { mutableStateOf(true) }
    var payload by remember { mutableStateOf<HostMediaPayload?>(null) }
    var loadError by remember { mutableStateOf<String?>(null) }
    var sharing by remember { mutableStateOf(false) }
    var shareError by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(retryTick) {
        loading = true
        loadError = null
        val result = withContext(Dispatchers.IO) { loadBytes() }
        when (result) {
            is HostCallResult.Success -> {
                payload = result.value
                loadError = null
            }
            is HostCallResult.Failure -> {
                payload = null
                loadError = result.error.displayMessage ?: "The PDF could not be loaded."
            }
        }
        loading = false
    }

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(
            usePlatformDefaultWidth = false,
            decorFitsSystemWindows = false,
        ),
    ) {
        BackHandler(enabled = true) { onDismiss() }

        Column(
            modifier = Modifier
                .fillMaxSize()
                .background(colors.card)
                .windowInsetsPadding(WindowInsets.statusBars)
                .windowInsetsPadding(WindowInsets.navigationBars),
        ) {
            // Top bar matching RN PdfDocumentPreview: title + Save or share + Close.
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = GoatTokens.HeaderRowHeight)
                    .padding(horizontal = 12.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    text = payload?.name?.ifBlank { title } ?: title.ifBlank { "PDF" },
                    style = MaterialTheme.typography.titleMedium,
                    color = colors.foreground,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier
                        .weight(1f)
                        .padding(start = 4.dp)
                        .semantics { heading() },
                )
                val activePayload = payload
                if (activePayload != null) {
                    IconButton(
                        onClick = {
                            if (sharing) return@IconButton
                            sharing = true
                            scope.launch {
                                val ok = withContext(Dispatchers.IO) {
                                    RichContentSharing.shareBytes(
                                        context = context,
                                        fileName = activePayload.name.ifBlank { title.ifBlank { "document.pdf" } },
                                        mimeType = activePayload.mimeType.ifBlank { "application/pdf" },
                                        bytes = activePayload.bytes,
                                    )
                                }
                                sharing = false
                                if (!ok) shareError = "Please try again."
                            }
                        },
                        enabled = !sharing,
                        modifier = Modifier.size(GoatTokens.MinTouchTarget),
                    ) {
                        Icon(
                            imageVector = Icons.Outlined.Share,
                            contentDescription = "Save or share",
                            tint = colors.foreground,
                            modifier = Modifier.size(20.dp),
                        )
                    }
                }
                Surface(
                    onClick = onDismiss,
                    shape = RoundedCornerShape(14.dp),
                    color = colors.groupedCard,
                    modifier = Modifier.heightIn(min = GoatTokens.MinTouchTarget),
                ) {
                    Box(
                        contentAlignment = Alignment.Center,
                        modifier = Modifier.padding(horizontal = 16.dp),
                    ) {
                        Text(
                            text = "Close",
                            style = MaterialTheme.typography.labelLarge,
                            color = colors.foreground,
                        )
                    }
                }
            }

            HorizontalDivider(color = colors.border, thickness = GoatTokens.BorderWidth)

            PdfPagesBody(
                bytes = payload?.bytes,
                loading = loading,
                errorMessage = loadError,
                onRetry = { retryTick++ },
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f),
            )
        }

        shareError?.let { message ->
            AlertDialog(
                onDismissRequest = { shareError = null },
                title = { Text("Could not share file") },
                text = { Text(message) },
                confirmButton = {
                    TextButton(onClick = { shareError = null }) { Text("OK") }
                },
            )
        }
    }
}

/**
 * Renders PDF bytes page-by-page using [android.graphics.pdf.PdfRenderer], matching RN's
 * `PdfPreview.android.tsx` loading and failure copy.
 */
@Composable
internal fun PdfPagesBody(
    bytes: ByteArray?,
    loading: Boolean,
    errorMessage: String?,
    onRetry: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    val colors = GoatTheme.colors
    var handle by remember(bytes) { mutableStateOf<PdfRendererHandle?>(null) }
    var renderError by remember(bytes) { mutableStateOf<String?>(null) }
    var openingRenderer by remember(bytes) { mutableStateOf(bytes != null) }

    LaunchedEffect(bytes) {
        if (bytes == null) {
            handle = null
            renderError = null
            openingRenderer = false
            return@LaunchedEffect
        }
        openingRenderer = true
        renderError = null
        val opened = withContext(Dispatchers.IO) {
            runCatching {
                val folder = File(context.cacheDir, PDF_CACHE_FOLDER).apply { mkdirs() }
                val file = File(folder, "${UUID.randomUUID()}.pdf")
                file.writeBytes(bytes)
                val pfd = ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
                try {
                    val renderer = PdfRenderer(pfd)
                    val count = renderer.pageCount
                    if (count <= 0) {
                        renderer.close()
                        pfd.close()
                        file.delete()
                        null
                    } else {
                        PdfRendererHandle(file, pfd, renderer, count)
                    }
                } catch (cause: Throwable) {
                    runCatching { pfd.close() }
                    runCatching { file.delete() }
                    throw cause
                }
            }
        }
        opened.fold(
            onSuccess = { created ->
                if (created == null) {
                    renderError = "The PDF could not be rendered. It may be damaged or password protected."
                } else {
                    handle = created
                }
            },
            onFailure = {
                renderError = "The PDF could not be rendered. It may be damaged or password protected."
            },
        )
        openingRenderer = false
    }

    DisposableEffect(handle) {
        val current = handle
        onDispose {
            current?.close()
        }
    }

    val effectiveError = errorMessage ?: renderError
    when {
        effectiveError != null -> {
            Column(
                modifier = modifier
                    .fillMaxSize()
                    .background(colors.card),
                verticalArrangement = Arrangement.spacedBy(16.dp),
            ) {
                Surface(
                    color = colors.warningSurface,
                    border = BorderStroke(GoatTokens.BorderWidth, colors.warningBorder),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Column(
                        modifier = Modifier.padding(horizontal = 16.dp, vertical = 10.dp),
                        verticalArrangement = Arrangement.spacedBy(2.dp),
                    ) {
                        Text(
                            text = "COULD NOT LOAD PDF",
                            style = MaterialTheme.typography.labelSmall.copy(fontWeight = FontWeight.Bold),
                            color = colors.warning,
                        )
                        Text(
                            text = effectiveError,
                            style = MaterialTheme.typography.bodySmall,
                            color = colors.warning,
                        )
                    }
                }
                Box(
                    modifier = Modifier.fillMaxWidth(),
                    contentAlignment = Alignment.Center,
                ) {
                    Button(
                        onClick = onRetry,
                        shape = RoundedCornerShape(GoatTokens.CardRadius),
                        colors = ButtonDefaults.buttonColors(
                            containerColor = colors.primary,
                            contentColor = colors.onPrimary,
                        ),
                        modifier = Modifier.heightIn(min = GoatTokens.MinTouchTarget),
                    ) {
                        Text("Try again")
                    }
                }
            }
        }
        loading || openingRenderer || handle == null -> {
            Column(
                modifier = modifier
                    .fillMaxSize()
                    .background(colors.card)
                    .padding(24.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterVertically),
            ) {
                CircularProgressIndicator(
                    color = colors.foreground,
                    strokeWidth = 2.dp,
                    modifier = Modifier.size(28.dp),
                )
                Text(
                    text = "Loading PDF…",
                    style = MaterialTheme.typography.bodyMedium,
                    color = colors.foregroundMuted,
                    textAlign = TextAlign.Center,
                )
            }
        }
        else -> {
            val activeHandle = handle!!
            LazyColumn(
                modifier = modifier
                    .fillMaxSize()
                    .background(colors.screen),
                contentPadding = PaddingValues(12.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                items(count = activeHandle.pageCount, key = { index -> index }) { pageIndex ->
                    PdfPageCard(
                        handle = activeHandle,
                        pageIndex = pageIndex,
                        totalPages = activeHandle.pageCount,
                    )
                }
            }
        }
    }
}

@Composable
private fun PdfPageCard(
    handle: PdfRendererHandle,
    pageIndex: Int,
    totalPages: Int,
) {
    val colors = GoatTheme.colors
    var pageBitmap by remember(handle, pageIndex) { mutableStateOf<ImageBitmap?>(null) }
    var aspectRatio by remember(handle, pageIndex) { mutableStateOf(0.77f) }

    LaunchedEffect(handle, pageIndex) {
        val rendered = withContext(Dispatchers.IO) {
            handle.mutex.withLock {
                if (handle.closed) return@withLock null
                runCatching {
                    handle.renderer.openPage(pageIndex).use { page ->
                        val pageW = page.width.coerceAtLeast(1)
                        val pageH = page.height.coerceAtLeast(1)
                        val scale = minOf(
                            PDF_RENDER_MAX_WIDTH_PX.toFloat() / pageW,
                            PDF_RENDER_MAX_HEIGHT_PX.toFloat() / pageH,
                            2f,
                        ).coerceAtLeast(0.5f)
                        val targetW = (pageW * scale).roundToInt().coerceAtLeast(1)
                        val targetH = (pageH * scale).roundToInt().coerceAtLeast(1)
                        val bitmap = Bitmap.createBitmap(targetW, targetH, Bitmap.Config.ARGB_8888)
                        Canvas(bitmap).drawColor(AndroidColor.WHITE)
                        page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                        bitmap to (pageW.toFloat() / pageH.toFloat())
                    }
                }.getOrNull()
            }
        }
        if (rendered != null) {
            pageBitmap = rendered.first.asImageBitmap()
            aspectRatio = rendered.second.coerceIn(0.4f, 2.5f)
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
        val bitmap = pageBitmap
        if (bitmap != null) {
            Image(
                bitmap = bitmap,
                contentDescription = "Page ${pageIndex + 1} of $totalPages",
                contentScale = ContentScale.FillWidth,
                modifier = Modifier
                    .fillMaxWidth()
                    .aspectRatio(aspectRatio),
            )
        } else {
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .aspectRatio(aspectRatio),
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
