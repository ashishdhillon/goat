package si.goat.mobile.features.richcontent.media

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.MoreVert
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import si.goat.mobile.core.GoatRichContentHost
import si.goat.mobile.core.HostCallResult
import si.goat.mobile.core.HostMediaPayload
import si.goat.mobile.features.richcontent.ProvideRichContent
import si.goat.mobile.features.richcontent.RichContentScope
import si.goat.mobile.features.richcontent.RichContentSharing
import si.goat.mobile.features.richcontent.markdown.RichMarkdownDocument
import si.goat.mobile.navigation.GoatRoute
import si.goat.mobile.navigation.LocalGoatNavigator
import si.goat.mobile.ui.theme.GoatTheme
import si.goat.mobile.ui.theme.GoatTokens

private data class LoadedAttachmentDocument(
    val payload: HostMediaPayload,
    val kind: AttachmentPreviewKind,
    val textContent: DecodedTextPreview?,
    val table: DelimitedTable?,
)

/**
 * Native Android `ThreadAttachment` route screen matching RN `features/files/AttachmentFileScreen.tsx`,
 * `FileModeSwitch.tsx`, and `AttachmentDocumentBody.tsx`.
 *
 * Loads attachment bytes, name and MIME type from [host], classifies the preview kind, renders the
 * appropriate body (text/code with line numbers and word wrap, Markdown via [RichMarkdownDocument],
 * CSV/TSV delimited table, HTML, zoomable image, PDF pages, or RN's unsupported state), and provides
 * the Android app bar with the `"File actions"` overflow menu.
 */
@Composable
fun AttachmentFileScreen(
    route: GoatRoute.ThreadAttachment,
    host: GoatRichContentHost,
    modifier: Modifier = Modifier,
) {
    val colors = GoatTheme.colors
    val context = LocalContext.current
    val navigator = LocalGoatNavigator.current
    val coroutineScope = rememberCoroutineScope()

    var retryRevision by remember(route) { mutableIntStateOf(0) }
    var loading by remember(route) { mutableStateOf(true) }
    var loadError by remember(route) { mutableStateOf<String?>(null) }
    var document by remember(route) { mutableStateOf<LoadedAttachmentDocument?>(null) }

    var rendered by remember(route) { mutableStateOf(true) }
    var wordWrap by remember(route) { mutableStateOf(true) }
    var menuExpanded by remember { mutableStateOf(false) }
    var sharing by remember { mutableStateOf(false) }
    var shareError by remember { mutableStateOf<String?>(null) }

    BackHandler(enabled = true) { navigator.goBack() }

    LaunchedEffect(route.ref.environmentId, route.ref.threadId, route.attachmentId, retryRevision) {
        loading = true
        loadError = null
        val result = withContext(Dispatchers.IO) {
            host.loadThreadAttachment(
                environmentId = route.ref.environmentId,
                threadId = route.ref.threadId,
                attachmentId = route.attachmentId,
            )
        }
        when (result) {
            is HostCallResult.Failure -> {
                document = null
                loadError = result.error.displayMessage ?: "The attachment is unavailable."
            }
            is HostCallResult.Success -> {
                val payload = result.value
                val parsed = withContext(Dispatchers.Default) {
                    val kind = classifyAttachmentPreviewKind(payload.name, payload.mimeType)
                    val isTextBased = kind == AttachmentPreviewKind.TEXT ||
                        kind == AttachmentPreviewKind.MARKDOWN ||
                        kind == AttachmentPreviewKind.HTML
                    val textPreview = if (isTextBased) decodeTextPreview(payload.bytes) else null
                    val delimiter = attachmentDelimiter(payload.name, payload.mimeType)
                    val table = if (textPreview != null && delimiter != null) {
                        parseDelimitedPreview(textPreview.text, delimiter)
                    } else {
                        null
                    }
                    LoadedAttachmentDocument(
                        payload = payload,
                        kind = kind,
                        textContent = textPreview,
                        table = table,
                    )
                }
                document = parsed
                loadError = null
            }
        }
        loading = false
    }

    val activeDoc = document
    val payload = activeDoc?.payload
    val fileName = payload?.name?.ifBlank { "Attachment" } ?: "Attachment"
    val sizeBytes = payload?.bytes?.size?.toLong() ?: 0L
    val subtitle = if (sizeBytes > 0L) {
        "Attachment · ${formatAttachmentSize(sizeBytes)}"
    } else {
        "Attachment"
    }

    val (renderedMode, activeMode) = if (activeDoc != null) {
        resolveAttachmentPresentation(
            kind = activeDoc.kind,
            hasTable = activeDoc.table != null,
            rendered = rendered,
        )
    } else {
        null to AttachmentActiveMode.SOURCE
    }

    val showModeSwitch = renderedMode == AttachmentRenderedMode.MARKDOWN ||
        renderedMode == AttachmentRenderedMode.HTML

    val triggerShare: () -> Unit = {
        val currentPayload = payload
        if (currentPayload != null && !sharing) {
            sharing = true
            coroutineScope.launch {
                val ok = withContext(Dispatchers.IO) {
                    RichContentSharing.shareBytes(
                        context = context,
                        fileName = currentPayload.name.ifBlank { "attachment" },
                        mimeType = currentPayload.mimeType.ifBlank { "application/octet-stream" },
                        bytes = currentPayload.bytes,
                    )
                }
                sharing = false
                if (!ok) {
                    shareError = "Please try again."
                }
            }
        }
    }

    Column(
        modifier = modifier
            .fillMaxSize()
            .background(colors.screen)
            .windowInsetsPadding(WindowInsets.navigationBars),
    ) {
        // Android top app bar matching RN AndroidScreenHeader in AttachmentFileScreen.tsx
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(colors.card)
                .windowInsetsPadding(WindowInsets.statusBars)
                .heightIn(min = GoatTokens.HeaderRowHeight)
                .padding(horizontal = 4.dp, vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            IconButton(
                onClick = { navigator.goBack() },
                modifier = Modifier.size(GoatTokens.MinTouchTarget),
            ) {
                Icon(
                    imageVector = Icons.AutoMirrored.Rounded.ArrowBack,
                    contentDescription = "Navigate up",
                    tint = colors.foreground,
                    modifier = Modifier.size(22.dp),
                )
            }

            Column(
                modifier = Modifier
                    .weight(1f)
                    .padding(horizontal = 4.dp),
            ) {
                Text(
                    text = fileName,
                    style = MaterialTheme.typography.titleMedium,
                    color = colors.foreground,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.semantics { heading() },
                )
                Text(
                    text = subtitle,
                    style = MaterialTheme.typography.bodySmall,
                    color = colors.foregroundMuted,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }

            if (activeDoc != null && payload != null) {
                Box {
                    IconButton(
                        onClick = { menuExpanded = true },
                        modifier = Modifier.size(GoatTokens.MinTouchTarget),
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.MoreVert,
                            contentDescription = "File actions",
                            tint = colors.foreground,
                            modifier = Modifier.size(22.dp),
                        )
                    }

                    DropdownMenu(
                        expanded = menuExpanded,
                        onDismissRequest = { menuExpanded = false },
                        containerColor = colors.card,
                    ) {
                        if (renderedMode != null) {
                            val previewLabel = if (renderedMode == AttachmentRenderedMode.TABLE) {
                                "Table"
                            } else {
                                "Preview"
                            }
                            val previewSelected = activeMode != AttachmentActiveMode.SOURCE
                            DropdownMenuItem(
                                text = { Text(previewLabel, color = colors.foreground) },
                                trailingIcon = if (previewSelected) {
                                    {
                                        Icon(
                                            imageVector = Icons.Rounded.Check,
                                            contentDescription = null,
                                            tint = colors.foreground,
                                            modifier = Modifier.size(18.dp),
                                        )
                                    }
                                } else {
                                    null
                                },
                                onClick = {
                                    menuExpanded = false
                                    rendered = true
                                },
                            )
                            DropdownMenuItem(
                                text = { Text("Source", color = colors.foreground) },
                                trailingIcon = if (!previewSelected) {
                                    {
                                        Icon(
                                            imageVector = Icons.Rounded.Check,
                                            contentDescription = null,
                                            tint = colors.foreground,
                                            modifier = Modifier.size(18.dp),
                                        )
                                    }
                                } else {
                                    null
                                },
                                onClick = {
                                    menuExpanded = false
                                    rendered = false
                                },
                            )
                            HorizontalDivider(color = colors.divider)
                        }

                        val textContent = activeDoc.textContent
                        if (textContent != null && activeMode == AttachmentActiveMode.SOURCE) {
                            DropdownMenuItem(
                                text = {
                                    Text(
                                        text = if (wordWrap) "Disable word wrap" else "Enable word wrap",
                                        color = colors.foreground,
                                    )
                                },
                                onClick = {
                                    menuExpanded = false
                                    wordWrap = !wordWrap
                                },
                            )
                        }

                        if (textContent != null) {
                            DropdownMenuItem(
                                text = {
                                    Text(
                                        text = if (textContent.truncated) "Copy preview" else "Copy contents",
                                        color = colors.foreground,
                                    )
                                },
                                onClick = {
                                    menuExpanded = false
                                    RichContentSharing.copyText(
                                        context = context,
                                        text = textContent.text,
                                        label = fileName,
                                    )
                                },
                            )
                        }

                        DropdownMenuItem(
                            text = {
                                Text(
                                    text = if (sharing) "Opening share sheet…" else "Save or share",
                                    color = colors.foreground,
                                )
                            },
                            enabled = !sharing,
                            onClick = {
                                menuExpanded = false
                                triggerShare()
                            },
                        )
                    }
                }
            }
        }

        HorizontalDivider(color = colors.border, thickness = GoatTokens.BorderWidth)

        if (showModeSwitch) {
            AttachmentModeSwitch(
                rendered = rendered,
                onChange = { rendered = it },
            )
        }

        Box(
            modifier = Modifier
                .fillMaxWidth()
                .weight(1f),
        ) {
            when {
                loadError != null -> {
                    AttachmentMessageState(
                        title = "File unavailable",
                        detail = loadError!!,
                        actionLabel = "Try again",
                        onAction = { retryRevision++ },
                    )
                }

                loading || activeDoc == null || payload == null -> {
                    AttachmentLoadingState(message = "Loading file…")
                }

                activeDoc.textContent != null -> {
                    val content = activeDoc.textContent
                    Column(modifier = Modifier.fillMaxSize()) {
                        if (content.truncated) {
                            AttachmentPreviewNotice(
                                title = "Partial file",
                                message = "Preview limited to the first 1 MB. Save or share the file to read it in full.",
                            )
                        }
                        when {
                            activeDoc.table != null && activeMode == AttachmentActiveMode.TABLE -> {
                                AttachmentDelimitedTableBody(
                                    table = activeDoc.table,
                                    modifier = Modifier.weight(1f),
                                )
                            }

                            activeMode == AttachmentActiveMode.MARKDOWN -> {
                                val markdownScope = remember(host, route.ref) {
                                    RichContentScope(
                                        host = host,
                                        environmentId = route.ref.environmentId,
                                        threadId = route.ref.threadId,
                                        machineLabel = "",
                                    )
                                }
                                ProvideRichContent(markdownScope) {
                                    Box(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .weight(1f)
                                            .background(colors.screen)
                                            .verticalScroll(rememberScrollState())
                                            .padding(16.dp),
                                    ) {
                                        RichMarkdownDocument(markdown = content.text)
                                    }
                                }
                            }

                            activeMode == AttachmentActiveMode.HTML -> {
                                LockedDownHtmlView(
                                    html = content.text,
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .weight(1f),
                                )
                            }

                            else -> {
                                AttachmentSourceCodeBody(
                                    text = content.text,
                                    wordWrap = wordWrap,
                                    modifier = Modifier.weight(1f),
                                )
                            }
                        }
                    }
                }

                activeDoc.kind == AttachmentPreviewKind.IMAGE -> {
                    AttachmentZoomableImageBody(
                        payload = payload,
                        onRetry = { retryRevision++ },
                    )
                }

                activeDoc.kind == AttachmentPreviewKind.PDF -> {
                    val pdfArgs = buildPdfPreviewArgs(payload)
                    PdfPagesBody(
                        bytes = pdfArgs.bytes,
                        loading = false,
                        errorMessage = null,
                        onRetry = { retryRevision++ },
                        sourceUri = pdfArgs.sourceUri,
                        initialPage = pdfArgs.initialPage,
                    )
                }

                else -> {
                    AttachmentMessageState(
                        title = "No preview for this file",
                        detail = "No app on this device can show this format. Save or share it to open it elsewhere.",
                        actionLabel = if (sharing) "Opening share sheet…" else "Save or share",
                        actionEnabled = !sharing,
                        onAction = triggerShare,
                    )
                }
            }
        }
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
