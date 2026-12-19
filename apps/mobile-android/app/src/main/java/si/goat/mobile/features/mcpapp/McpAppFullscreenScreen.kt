package si.goat.mobile.features.mcpapp

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.isActive
import si.goat.mobile.core.GoatRichContentHost
import si.goat.mobile.core.HostCallResult
import si.goat.mobile.core.McpAppBridge
import si.goat.mobile.core.McpAppDocument
import si.goat.mobile.core.McpAppSession
import si.goat.mobile.features.richcontent.RichContentSharing
import si.goat.mobile.navigation.GoatRoute
import si.goat.mobile.navigation.LocalGoatNavigator
import si.goat.mobile.ui.theme.GoatTheme
import si.goat.mobile.ui.theme.GoatTokens

/**
 * Full-screen MCP app modal (`features/threads/McpAppFullscreenScreen.tsx` + `McpAppWebView.tsx`).
 * Resolves the stored tool call from [host], mounts the sandboxed outer-document WebView with a
 * secret-guarded JS relay, and connects every relayed frame message to [GoatRichContentHost.openMcpAppSession].
 */
@Composable
fun McpAppFullscreenScreen(
    route: GoatRoute.ThreadMcpApp,
    host: GoatRichContentHost,
) {
    val navigator = LocalGoatNavigator.current
    val environmentId = route.ref.environmentId
    val threadId = route.ref.threadId
    val itemId = route.itemId

    var didExit by remember(route) { mutableStateOf(false) }
    var exitPending by remember(route) { mutableStateOf(false) }
    val isTopRoute = navigator.topRoute == route || navigator.stack.none { it.route == route }

    val requestExit: () -> Unit = {
        if (!didExit) {
            if (isTopRoute) {
                didExit = true
                navigator.goBack()
            } else {
                exitPending = true
            }
        }
    }

    LaunchedEffect(isTopRoute, exitPending) {
        if (exitPending && isTopRoute && !didExit) {
            didExit = true
            navigator.goBack()
        }
    }

    BackHandler(enabled = true, onBack = requestExit)

    if (environmentId.isBlank() || threadId.isBlank() || itemId.isBlank()) {
        McpAppUnavailableScreen(onClose = requestExit)
        return
    }

    McpAppFullscreenContent(
        environmentId = environmentId,
        threadId = threadId,
        itemId = itemId,
        host = host,
        onClose = requestExit,
    )
}

@Composable
private fun McpAppUnavailableScreen(onClose: () -> Unit) {
    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(GoatTheme.colors.screen)
            .statusBarsPadding(),
    ) {
        McpAppHeader(title = MCP_APP_DEFAULT_TITLE, onClose = onClose)
        Box(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth()
                .navigationBarsPadding(),
        ) {
            Text(
                text = MCP_APP_UNAVAILABLE_TEXT,
                style = MaterialTheme.typography.bodyMedium,
                color = GoatTheme.colors.foregroundMuted,
                modifier = Modifier.padding(24.dp),
            )
        }
    }
}

@Composable
private fun McpAppHeader(
    title: String,
    onClose: () -> Unit,
) {
    val colors = GoatTheme.colors
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .background(colors.screen),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = GoatTokens.HeaderRowHeight)
                .padding(start = 16.dp, end = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                text = title,
                style = MaterialTheme.typography.titleMedium,
                color = colors.foreground,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier
                    .weight(1f)
                    .semantics { heading() },
            )
            IconButton(
                onClick = onClose,
                modifier = Modifier.size(GoatTokens.MinTouchTarget),
            ) {
                Icon(
                    imageVector = Icons.Rounded.Close,
                    contentDescription = MCP_APP_EXIT_FULLSCREEN_LABEL,
                    tint = colors.foreground,
                    modifier = Modifier.size(20.dp),
                )
            }
        }
        HorizontalDivider(
            thickness = GoatTokens.BorderWidth,
            color = colors.border,
        )
    }
}

@Composable
private fun McpAppFullscreenContent(
    environmentId: String,
    threadId: String,
    itemId: String,
    host: GoatRichContentHost,
    onClose: () -> Unit,
) {
    val context = LocalContext.current
    val mainHandler = remember { Handler(Looper.getMainLooper()) }
    val latestOnClose = rememberUpdatedState(onClose)
    val confirmController = remember(environmentId, threadId, itemId) { McpAppConfirmController() }
    val pendingConfirm by confirmController.pending.collectAsState()

    var phase by remember(environmentId, threadId, itemId) {
        mutableStateOf<McpAppBodyPhase>(McpAppBodyPhase.Resolving)
    }
    var lastDocument by remember(environmentId, threadId, itemId) {
        mutableStateOf<McpAppDocument?>(null)
    }
    var documentKeyCounter by remember(environmentId, threadId, itemId) { mutableIntStateOf(0) }
    var restoreNonce by remember(environmentId, threadId, itemId) { mutableIntStateOf(0) }

    LaunchedEffect(environmentId, threadId, itemId, restoreNonce) {
        if (restoreNonce == 0) {
            phase = McpAppBodyPhase.Resolving
        }
        when (val resolved = host.resolveMcpApp(environmentId, threadId, itemId, revision = null)) {
            is HostCallResult.Success -> {
                lastDocument = resolved.value
                phase = McpAppStateMachine.onResolved(resolved.value, documentKey = documentKeyCounter)
            }
            is HostCallResult.Failure -> {
                val fallback = lastDocument
                phase = if (restoreNonce > 0 && fallback != null) {
                    McpAppStateMachine.onRestore(fallback, previousDocumentKey = documentKeyCounter - 1)
                } else {
                    McpAppStateMachine.onResolveFailed()
                }
            }
        }
    }

    DisposableEffect(confirmController) {
        onDispose { confirmController.dismissAll() }
    }

    val headerTitle = when (val current = phase) {
        is McpAppBodyPhase.Active -> McpAppStateMachine.serverLabel(current.document.server)
        is McpAppBodyPhase.NavigatedAway -> current.server
        is McpAppBodyPhase.Closed -> current.server
        is McpAppBodyPhase.Failed -> current.server
        McpAppBodyPhase.Resolving,
        McpAppBodyPhase.Unavailable,
        -> MCP_APP_DEFAULT_TITLE
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(GoatTheme.colors.screen)
            .statusBarsPadding(),
    ) {
        McpAppHeader(title = headerTitle, onClose = onClose)
        Box(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth()
                .navigationBarsPadding(),
        ) {
            when (val current = phase) {
                McpAppBodyPhase.Resolving -> McpAppLoadingOverlay()
                McpAppBodyPhase.Unavailable -> {
                    Text(
                        text = MCP_APP_UNAVAILABLE_TEXT,
                        style = MaterialTheme.typography.bodyMedium,
                        color = GoatTheme.colors.foregroundMuted,
                        modifier = Modifier.padding(24.dp),
                    )
                }
                is McpAppBodyPhase.Active -> {
                    key(current.documentKey, current.generation) {
                        McpAppActiveSessionBody(
                            environmentId = environmentId,
                            threadId = threadId,
                            itemId = itemId,
                            document = current.document,
                            loaded = current.loaded,
                            host = host,
                            context = context,
                            mainHandler = mainHandler,
                            confirmController = confirmController,
                            onExitFullscreen = { latestOnClose.value() },
                            onPageLoaded = { phase = McpAppStateMachine.onPageLoaded(phase) },
                            onLoadError = { phase = McpAppStateMachine.onLoadError(phase) },
                            onRenderProcessGone = {
                                phase = McpAppStateMachine.onRenderProcessGone(phase)
                            },
                            onNavigatedAway = {
                                phase = McpAppStateMachine.onNavigatedAway(phase)
                            },
                            onSessionFailed = {
                                phase = McpAppStateMachine.onSessionFailed(current.document.server)
                            },
                        )
                    }
                }
                is McpAppBodyPhase.NavigatedAway -> {
                    McpAppCenteredStatusMessage(text = mcpAppNavigatedAwayText(current.server))
                }
                is McpAppBodyPhase.Closed -> {
                    McpAppClosedBody(
                        server = current.server,
                        onRestore = {
                            documentKeyCounter += 1
                            restoreNonce += 1
                        },
                    )
                }
                is McpAppBodyPhase.Failed -> {
                    McpAppCenteredStatusMessage(text = mcpAppUnableToLoadText(current.server))
                }
            }
        }
    }

    pendingConfirm?.let { prompt ->
        McpAppConfirmDialog(
            prompt = prompt,
            onApprove = { confirmController.respond(approved = true) },
            onDecline = { confirmController.respond(approved = false) },
        )
    }
}

@Composable
private fun McpAppActiveSessionBody(
    environmentId: String,
    threadId: String,
    itemId: String,
    document: McpAppDocument,
    loaded: Boolean,
    host: GoatRichContentHost,
    context: Context,
    mainHandler: Handler,
    confirmController: McpAppConfirmController,
    onExitFullscreen: () -> Unit,
    onPageLoaded: () -> Unit,
    onLoadError: () -> Unit,
    onRenderProcessGone: () -> Unit,
    onNavigatedAway: () -> Unit,
    onSessionFailed: () -> Unit,
) {
    val secret = remember { UUID.randomUUID().toString() }
    val webViewController = remember { McpAppWebViewController() }
    var session by remember { mutableStateOf<ManagedMcpAppSession?>(null) }

    val bridge = remember(context, confirmController, webViewController) {
        object : McpAppBridge {
            override fun postToApp(message: String) {
                webViewController.postToApp(message)
            }

            override suspend fun confirm(title: String, message: String, action: String): Boolean =
                confirmController.confirm(title, message, action)

            override fun openLink(url: String): Boolean = openExternalHttpLink(context, url)

            override fun shareFile(name: String, mimeType: String, bytes: ByteArray): Boolean {
                if (bytes.size > MCP_APP_MAX_DOWNLOAD_BYTES) return false
                return RichContentSharing.shareBytes(context, name, mimeType, bytes)
            }

            override fun exitFullscreen() {
                mainHandler.post { onExitFullscreen() }
            }
        }
    }

    LaunchedEffect(environmentId, threadId, itemId, bridge) {
        when (val opened = host.openMcpAppSession(environmentId, threadId, itemId, bridge)) {
            is HostCallResult.Success -> {
                if (isActive) {
                    session = ManagedMcpAppSession(opened.value)
                } else {
                    opened.value.close()
                }
            }
            is HostCallResult.Failure -> onSessionFailed()
        }
    }

    DisposableEffect(session) {
        val currentSession = session
        onDispose {
            confirmController.dismissAll()
            currentSession?.closeOnce()
        }
    }

    Box(modifier = Modifier.fillMaxSize()) {
        val activeSession = session
        if (activeSession != null) {
            McpAppWebViewHost(
                document = document,
                secret = secret,
                frameDomains = document.frameDomains,
                controller = webViewController,
                onRelayEvent = { event ->
                    when (event) {
                        McpAppRelayEvent.NavigatedAway -> {
                            confirmController.dismissAll()
                            activeSession.closeOnce()
                            onNavigatedAway()
                        }
                        is McpAppRelayEvent.FrameMessage -> {
                            webViewController.markPageReady()
                            activeSession.session.receive(event.messageJson, event.userActivated)
                        }
                    }
                },
                onPageLoaded = onPageLoaded,
                onLoadError = {
                    confirmController.dismissAll()
                    activeSession.closeOnce()
                    onLoadError()
                },
                onRenderProcessGone = {
                    confirmController.dismissAll()
                    activeSession.closeOnce()
                    onRenderProcessGone()
                },
            )
        }
        if (activeSession == null || !loaded) {
            McpAppLoadingOverlay()
        }
    }
}

private class ManagedMcpAppSession(
    val session: McpAppSession,
) {
    private val closed = AtomicBoolean(false)

    fun closeOnce() {
        if (closed.compareAndSet(false, true)) {
            session.close()
        }
    }
}

@Composable
private fun McpAppLoadingOverlay() {
    Box(
        modifier = Modifier.fillMaxSize(),
        contentAlignment = Alignment.Center,
    ) {
        CircularProgressIndicator(
            color = GoatTheme.colors.foreground,
            strokeWidth = 2.dp,
            modifier = Modifier.size(28.dp),
        )
    }
}

@Composable
private fun McpAppCenteredStatusMessage(text: String) {
    Box(
        modifier = Modifier
            .fillMaxSize()
            .padding(24.dp),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            text = text,
            style = MaterialTheme.typography.bodyMedium,
            color = GoatTheme.colors.foregroundMuted,
            textAlign = TextAlign.Center,
        )
    }
}

@Composable
private fun McpAppClosedBody(
    server: String,
    onRestore: () -> Unit,
) {
    val colors = GoatTheme.colors
    Column(
        modifier = Modifier
            .fillMaxSize()
            .padding(24.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterVertically),
    ) {
        Text(
            text = mcpAppClosedText(server),
            style = MaterialTheme.typography.bodyMedium,
            color = colors.foregroundMuted,
            textAlign = TextAlign.Center,
        )
        Button(
            onClick = onRestore,
            shape = RoundedCornerShape(GoatTokens.CardRadius),
            colors = ButtonDefaults.buttonColors(
                containerColor = colors.secondarySurface,
                contentColor = colors.onSecondarySurface,
            ),
            elevation = ButtonDefaults.buttonElevation(
                defaultElevation = 0.dp,
                pressedElevation = 0.dp,
            ),
            modifier = Modifier.heightIn(min = GoatTokens.MinTouchTarget),
        ) {
            Text(
                text = MCP_APP_SHOW_APP_LABEL,
                style = MaterialTheme.typography.labelLarge,
                color = colors.onSecondarySurface,
            )
        }
    }
}

@Composable
private fun McpAppConfirmDialog(
    prompt: McpAppConfirmPrompt,
    onApprove: () -> Unit,
    onDecline: () -> Unit,
) {
    val colors = GoatTheme.colors
    AlertDialog(
        onDismissRequest = onDecline,
        containerColor = colors.card,
        titleContentColor = colors.foreground,
        textContentColor = colors.foregroundMuted,
        title = {
            Text(
                text = prompt.title,
                style = MaterialTheme.typography.titleMedium,
                color = colors.foreground,
            )
        },
        text = {
            Text(
                text = prompt.message,
                style = MaterialTheme.typography.bodyMedium,
                color = colors.foregroundMuted,
                modifier = Modifier.verticalScroll(rememberScrollState()),
            )
        },
        confirmButton = {
            TextButton(
                onClick = onApprove,
                modifier = Modifier.heightIn(min = GoatTokens.MinTouchTarget),
            ) {
                Text(
                    text = prompt.action,
                    style = MaterialTheme.typography.labelLarge,
                    color = colors.foreground,
                )
            }
        },
        dismissButton = {
            TextButton(
                onClick = onDecline,
                modifier = Modifier.heightIn(min = GoatTokens.MinTouchTarget),
            ) {
                Text(
                    text = prompt.cancelLabel,
                    style = MaterialTheme.typography.labelLarge,
                    color = colors.foregroundMuted,
                )
            }
        },
    )
}

private fun openExternalHttpLink(context: Context, url: String): Boolean {
    if (!isAllowedMcpAppExternalUrl(url)) return false
    return runCatching {
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
        true
    }.getOrDefault(false)
}
