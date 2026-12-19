package si.goat.mobile.features.richcontent.media

import android.graphics.Bitmap
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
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
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import si.goat.mobile.core.HostCallResult
import si.goat.mobile.core.HostMediaPayload
import si.goat.mobile.features.mediaviewer.ImageLightboxView
import si.goat.mobile.features.mediaviewer.LightboxImageItem
import si.goat.mobile.features.mediaviewer.LightboxImageSource
import si.goat.mobile.features.richcontent.RichContentSharing
import si.goat.mobile.ui.theme.GoatTokens

internal data class GalleryEntry(
    val id: String,
    val title: String?,
    val contentDescription: String?,
    val mimeType: String,
    val fallbackName: String,
    val load: suspend () -> HostCallResult<HostMediaPayload>,
)

internal sealed interface DecodedMedia {
    data class Raster(
        val bitmap: Bitmap,
        val imageBitmap: ImageBitmap,
        val bytes: ByteArray,
        val name: String,
        val mimeType: String,
    ) : DecodedMedia

    data class Svg(
        val xml: String,
        val bytes: ByteArray,
        val name: String,
        val mimeType: String,
    ) : DecodedMedia

    data class Failed(val message: String?) : DecodedMedia
}

internal suspend fun loadAndDecodeMedia(
    fallbackName: String,
    fallbackMimeType: String,
    dispatcher: CoroutineDispatcher = Dispatchers.IO,
    load: suspend () -> HostCallResult<HostMediaPayload>,
): DecodedMedia {
    val result = withContext(dispatcher) { load() }
    return when (result) {
        is HostCallResult.Failure -> DecodedMedia.Failed(result.error.displayMessage)
        is HostCallResult.Success -> {
            val payload = result.value
            val resolvedName = payload.name.ifBlank { fallbackName }
            val resolvedMime = payload.mimeType.ifBlank { fallbackMimeType }
            if (isSvgPayload(resolvedName, resolvedMime, payload.bytes)) {
                val xml = decodeSvgXml(payload.bytes)
                if (xml != null) {
                    DecodedMedia.Svg(
                        xml = xml,
                        bytes = payload.bytes,
                        name = resolvedName,
                        mimeType = "image/svg+xml",
                    )
                } else {
                    DecodedMedia.Failed(null)
                }
            } else {
                val bitmap = decodeBoundedBitmap(payload.bytes, dispatcher = dispatcher)
                if (bitmap != null) {
                    DecodedMedia.Raster(
                        bitmap = bitmap,
                        imageBitmap = bitmap.asImageBitmap(),
                        bytes = payload.bytes,
                        name = resolvedName,
                        mimeType = resolvedMime.ifBlank { "image/png" },
                    )
                } else {
                    DecodedMedia.Failed(null)
                }
            }
        }
    }
}

private val PLACEHOLDER_BITMAP: ImageBitmap by lazy {
    Bitmap.createBitmap(1, 1, Bitmap.Config.ARGB_8888).asImageBitmap()
}

/**
 * Full-screen image gallery dialog built on top of the shared [ImageLightboxView].
 *
 * Uses [LightboxImageSource.BitmapSource] for every decoded raster page, lazily loads sibling images
 * in the message gallery off the main thread, and shares raw bytes through [RichContentSharing].
 */
@Composable
internal fun MediaImageGalleryDialog(
    entries: List<GalleryEntry>,
    initialIndex: Int,
    seedDecoded: Map<String, DecodedMedia>,
    onDismiss: () -> Unit,
) {
    if (entries.isEmpty()) return

    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val decodedMap = remember(entries) {
        mutableStateMapOf<String, DecodedMedia>().apply { putAll(seedDecoded) }
    }
    var retryTick by remember { mutableIntStateOf(0) }
    var shareError by remember { mutableStateOf<String?>(null) }

    // Load any gallery entries that were not already decoded by the thumbnail/inline view.
    LaunchedEffect(entries, retryTick) {
        entries.forEach { entry ->
            val existing = decodedMap[entry.id]
            if (existing == null || existing is DecodedMedia.Failed) {
                launch {
                    decodedMap[entry.id] = loadAndDecodeMedia(
                        fallbackName = entry.fallbackName,
                        fallbackMimeType = entry.mimeType,
                        load = entry.load,
                    )
                }
            }
        }
    }

    val lightboxItems = entries.map { entry ->
        val decoded = decodedMap[entry.id]
        val source = when (decoded) {
            is DecodedMedia.Raster -> LightboxImageSource.BitmapSource(decoded.imageBitmap)
            else -> LightboxImageSource.BitmapSource(PLACEHOLDER_BITMAP)
        }
        val mime = when (decoded) {
            is DecodedMedia.Raster -> decoded.mimeType
            is DecodedMedia.Svg -> decoded.mimeType
            else -> entry.mimeType
        }
        LightboxImageItem(
            id = entry.id,
            title = entry.title,
            contentDescription = entry.contentDescription,
            mimeType = mime,
            source = source,
        )
    }

    val allDecodedRaster = entries.all { decodedMap[it.id] is DecodedMedia.Raster }
    val safeStartIndex = clampGalleryIndex(initialIndex, entries.size)

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(
            usePlatformDefaultWidth = false,
            decorFitsSystemWindows = false,
        ),
    ) {
        Box(modifier = Modifier.fillMaxSize()) {
            ImageLightboxView(
                images = lightboxItems,
                initialIndex = safeStartIndex,
                onDismiss = onDismiss,
                onShare = { item ->
                    val entry = entries.firstOrNull { it.id == item.id } ?: return@ImageLightboxView
                    scope.launch {
                        val current = decodedMap[entry.id]
                        val resolved = if (current is DecodedMedia.Raster || current is DecodedMedia.Svg) {
                            current
                        } else {
                            loadAndDecodeMedia(
                                fallbackName = entry.fallbackName,
                                fallbackMimeType = entry.mimeType,
                                load = entry.load,
                            ).also {
                                decodedMap[entry.id] = it
                            }
                        }
                        val ok = when (resolved) {
                            is DecodedMedia.Raster -> withContext(Dispatchers.IO) {
                                RichContentSharing.shareBytes(context, resolved.name, resolved.mimeType, resolved.bytes)
                            }
                            is DecodedMedia.Svg -> withContext(Dispatchers.IO) {
                                RichContentSharing.shareBytes(context, resolved.name, resolved.mimeType, resolved.bytes)
                            }
                            is DecodedMedia.Failed -> false
                        }
                        if (!ok) {
                            shareError = "Please try again."
                        }
                    }
                },
                imageContent = if (allDecodedRaster) {
                    null
                } else {
                    { item ->
                        GalleryPageContent(
                            decoded = decodedMap[item.id],
                            contentDescriptionText = item.contentDescription ?: item.title ?: "Image",
                            onRetry = {
                                decodedMap.remove(item.id)
                                retryTick++
                            },
                        )
                    }
                },
            )

            shareError?.let { message ->
                AlertDialog(
                    onDismissRequest = { shareError = null },
                    title = { Text("Could not share file") },
                    text = { Text(message) },
                    confirmButton = {
                        TextButton(onClick = { shareError = null }) {
                            Text("OK")
                        }
                    },
                )
            }
        }
    }
}

@Composable
private fun GalleryPageContent(
    decoded: DecodedMedia?,
    contentDescriptionText: String,
    onRetry: () -> Unit,
) {
    when (decoded) {
        is DecodedMedia.Raster -> {
            Image(
                bitmap = decoded.imageBitmap,
                contentDescription = contentDescriptionText,
                contentScale = ContentScale.Fit,
                modifier = Modifier.fillMaxSize(),
            )
        }
        is DecodedMedia.Svg -> {
            LockedDownSvgView(
                svgXml = decoded.xml,
                contentDescriptionText = contentDescriptionText,
                modifier = Modifier.fillMaxSize(),
            )
        }
        is DecodedMedia.Failed -> {
            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(8.dp),
                modifier = Modifier.padding(24.dp),
            ) {
                Text(
                    text = decoded.message?.let { "Image unavailable. $it" } ?: "Image unavailable",
                    style = MaterialTheme.typography.bodyMedium,
                    color = GoatTokens.DarkColors.foregroundMuted,
                    textAlign = TextAlign.Center,
                )
                TextButton(
                    onClick = onRetry,
                    modifier = Modifier.heightIn(min = GoatTokens.MinTouchTarget),
                ) {
                    Text(
                        text = "Try again",
                        color = GoatTokens.DarkPrimaryInk,
                    )
                }
            }
        }
        null -> {
            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(10.dp),
                modifier = Modifier
                    .padding(24.dp)
                    .semantics { contentDescription = "Loading image…" },
            ) {
                CircularProgressIndicator(
                    color = GoatTokens.DarkPrimaryInk,
                    strokeWidth = 2.dp,
                    modifier = Modifier.size(28.dp),
                )
                Text(
                    text = "Loading image…",
                    style = MaterialTheme.typography.bodySmall,
                    color = GoatTokens.DarkColors.foregroundMuted,
                )
            }
        }
    }
}
