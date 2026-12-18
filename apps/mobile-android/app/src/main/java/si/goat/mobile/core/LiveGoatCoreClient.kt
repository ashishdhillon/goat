package si.goat.mobile.core

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import org.json.JSONObject
import si.goat.mobile.lifecycle.GoatLifecycleParticipant
import si.goat.mobile.lifecycle.GoatMemoryTrimParticipant
import si.goat.mobile.lifecycle.MemoryPressureLevel
import si.goat.mobile.ui.features.pairing.PairingParseResult
import si.goat.mobile.ui.features.pairing.PairingParser
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Live M1-INT UniFFI Megazord runtime client (1:1 mirror of iOS SSOT `LiveGoatCoreClient.swift`):
 * - Zero-ping-pong wake + pull-drain loop bounded by 64 KiB batches (re-arms on cap if `hasMore`).
 * - Race-free RPC correlation with bounded early-response buffering (cap 128) and explicit
 *   `rpcOk == false` error propagation + per-environment disconnect failure cleanup.
 * - Per-environment socket tracking: explicit `environmentId` never falls back across hosts.
 * - Coordinated dual-SQLite `0xdead10cc` lifecycle via [GoatLifecycleParticipant] (`ON_STOP` ->
 *   `quiesceAndClose`, `ON_START`/`ON_RESUME` -> `resumeWrites`) and [GoatMemoryTrimParticipant].
 * - Surfacing lock-free atomic [FfiBoundaryMetricsSnapshot] via [FfiMetricsProvider].
 */
class LiveGoatCoreClient(
    private val bridge: NativeClientBridge,
    override val penChannel: PenChannel = PenChannel.fromBuildConfig(),
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
    private val clockMs: () -> Long = { System.currentTimeMillis() },
) : GoatCoreClient, FfiMetricsProvider, GoatLifecycleParticipant, GoatMemoryTrimParticipant {

    private data class AttachedSocket(
        val environmentId: String,
        val socketId: String,
        val attachmentEpoch: Long,
        val connected: Boolean,
    )

    private data class PendingRpc(
        val environmentId: String,
        val deferred: CompletableDeferred<Result<String>>,
    )

    private val _workspace = MutableStateFlow(
        WorkspaceSnapshot(
            connectionState = CoreConnectionState.Disconnected,
            activeEnvironmentName = null,
            accountInitial = "G",
            needsYouCount = 0,
            bots = emptyList(),
            threads = emptyList(),
            inboxItems = emptyList(),
            librarySections = UnboundGoatCoreClient.DEFAULT_LIBRARY_SECTIONS,
            hosts = emptyList(),
        ),
    )
    override val workspace: StateFlow<WorkspaceSnapshot> = _workspace.asStateFlow()

    private val _pairingState = MutableStateFlow<PairingState>(PairingState.Ready)
    override val pairingState: StateFlow<PairingState> = _pairingState.asStateFlow()

    private val _preferences = MutableStateFlow(AppPreferences())
    override val preferences: StateFlow<AppPreferences> = _preferences.asStateFlow()

    private val threadFlows = ConcurrentHashMap<String, MutableStateFlow<ThreadDetailSnapshot?>>()
    private val deltaFlows = ConcurrentHashMap<String, MutableStateFlow<String>>()
    private val attachedSockets = ConcurrentHashMap<String, AttachedSocket>()

    private val rpcLock = Any()
    private val pendingRpc = HashMap<String, PendingRpc>()
    private val earlyResponses = LinkedHashMap<String, Result<String>>()
    private val draining = AtomicBoolean(false)
    private val wakePending = AtomicBoolean(false)

    @Volatile private var wakeSubscriptionId: Long? = null
    @Volatile private var activeEnvironmentId: String = "default"
    @Volatile var lastQuiesceReport: NativeClientQuiesceReport? = null
        private set

    init {
        attachedSockets["default"] = AttachedSocket(
            environmentId = "default",
            socketId = "pen-primary",
            attachmentEpoch = 1L,
            connected = true,
        )
        wakeSubscriptionId = runCatching {
            bridge.subscribeWake { scheduleDrain() }
        }.getOrNull()
        scheduleDrain()
    }

    override fun currentFfiMetrics(): FfiBoundaryMetricsSnapshot = bridge.ffiMetrics()

    fun setActiveSurface(surface: NativeClientSurface) {
        runCatching { bridge.setActiveSurface(surface, clockMs()) }
    }

    fun updateActiveSession(environmentId: String, socketId: String, attachmentEpoch: Long, connected: Boolean = true) {
        if (environmentId.isBlank()) return
        activeEnvironmentId = environmentId
        attachedSockets[environmentId] = AttachedSocket(
            environmentId = environmentId,
            socketId = socketId,
            attachmentEpoch = attachmentEpoch,
            connected = connected,
        )
        if (!connected) {
            failPendingRpcsForEnvironment(environmentId, "Environment '$environmentId' disconnected.")
        }
    }

    fun close() {
        wakeSubscriptionId?.let { id -> runCatching { bridge.unsubscribeWake(id) } }
        wakeSubscriptionId = null
        failAllPendingRpcs("LiveGoatCoreClient closed.")
        lastQuiesceReport = runCatching { bridge.shutdown(clockMs()) }.getOrNull()
    }

    private fun scheduleDrain() {
        wakePending.set(true)
        if (!draining.compareAndSet(false, true)) return
        scope.launch {
            try {
                while (wakePending.getAndSet(false)) {
                    drainAllPendingBatches()
                }
            } finally {
                draining.set(false)
                if (wakePending.get()) {
                    scheduleDrain()
                }
            }
        }
    }

    private fun drainAllPendingBatches() {
        var safetyIterations = 0
        while (safetyIterations < MAX_DRAIN_BATCHES_PER_PASS) {
            safetyIterations++
            val batch = runCatching { bridge.drainChanges(65_536L) }.getOrNull() ?: return
            batch.changes.forEach(::applyChange)
            if (!batch.hasMore) return
        }
        // Re-arm wake when exiting at batch cap with more changes waiting so drain never wedges.
        wakePending.set(true)
    }

    private fun applyChange(change: NativeClientChange) {
        when (change.kind) {
            NativeClientChangeKind.RPC_RESPONSE -> {
                val reqId = change.requestId ?: return
                val result: Result<String> = if (change.rpcOk) {
                    Result.success(change.payloadJson)
                } else {
                    val code = change.rpcErrorCode?.let { " ($it)" }.orEmpty()
                    Result.failure(IllegalStateException("Host RPC failed$code."))
                }
                val waiter = synchronized(rpcLock) {
                    val existing = pendingRpc.remove(reqId)
                    if (existing == null) {
                        if (earlyResponses.size >= MAX_EARLY_RPC_RESPONSES) {
                            earlyResponses.iterator().let { it.next(); it.remove() }
                        }
                        earlyResponses[reqId] = result
                    }
                    existing
                }
                waiter?.deferred?.complete(result)
            }
            NativeClientChangeKind.THREAD_FEED_DELTA -> {
                val tid = change.threadId ?: return
                val scopedKey = HostScopedThreadId.of(change.environmentId, tid).canonicalKey
                deltaFlows.computeIfAbsent(tid) { MutableStateFlow("") }.value = change.payloadJson
                deltaFlows.computeIfAbsent(scopedKey) { MutableStateFlow("") }.value = change.payloadJson
            }
            NativeClientChangeKind.SUPERVISOR_STATE -> {
                val envId = change.environmentId?.takeIf { it.isNotBlank() } ?: return
                val connected = change.socketConnected ?: true
                val sockId = change.socketId?.takeIf { it.isNotBlank() }
                    ?: attachedSockets[envId]?.socketId
                    ?: "pen-primary"
                attachedSockets[envId] = AttachedSocket(
                    environmentId = envId,
                    socketId = sockId,
                    attachmentEpoch = change.attachmentEpoch.takeIf { it > 0L }
                        ?: attachedSockets[envId]?.attachmentEpoch
                        ?: 1L,
                    connected = connected,
                )
                if (connected) {
                    activeEnvironmentId = envId
                } else {
                    failPendingRpcsForEnvironment(envId, "Host '$envId' disconnected.")
                }
            }
            else -> Unit
        }
    }

    private fun failPendingRpcsForEnvironment(environmentId: String, reason: String) {
        val doomed = synchronized(rpcLock) {
            val matching = pendingRpc.entries.filter { it.value.environmentId == environmentId }
            matching.forEach { pendingRpc.remove(it.key) }
            matching.map { it.value.deferred }
        }
        val failure = Result.failure<String>(IllegalStateException(reason))
        doomed.forEach { it.complete(failure) }
    }

    private fun failAllPendingRpcs(reason: String) {
        val all = synchronized(rpcLock) {
            val list = pendingRpc.values.map { it.deferred }
            pendingRpc.clear()
            list
        }
        val failure = Result.failure<String>(IllegalStateException(reason))
        all.forEach { it.complete(failure) }
    }

    private fun resolveSocketForRpc(explicitEnvironmentId: String?): Result<AttachedSocket> {
        if (!explicitEnvironmentId.isNullOrBlank()) {
            val sock = attachedSockets[explicitEnvironmentId]
            return if (sock != null && sock.connected) {
                Result.success(sock)
            } else {
                Result.failure(IllegalStateException("Host '$explicitEnvironmentId' is offline."))
            }
        }
        val active = attachedSockets[activeEnvironmentId]?.takeIf { it.connected }
            ?: attachedSockets.values.firstOrNull { it.connected }
            ?: return Result.failure(IllegalStateException("No connected host socket available."))
        return Result.success(active)
    }

    internal suspend fun invokeCanonicalRpc(
        method: String,
        params: Map<String, Any?> = emptyMap(),
        environmentId: String? = null,
        timeoutMs: Long = 12_000L,
    ): Result<String> {
        val socket = resolveSocketForRpc(environmentId).getOrElse { return Result.failure(it) }
        return runCatching {
            val canonical = bridge.canonicalMethod(method)
            val paramsJson = JSONObject(params.filterValues { it != null }).toString()
            val clientReqId = "rpc-${UUID.randomUUID()}"
            val frame = bridge.sendRpcRequest(
                spec = NativeClientRpcSpec(
                    environmentId = socket.environmentId,
                    method = canonical,
                    paramsJson = paramsJson,
                    timeoutMs = timeoutMs,
                ),
                socketId = socket.socketId,
                attachmentEpoch = socket.attachmentEpoch,
                clientRequestId = clientReqId,
                sendViaPen = true,
                nowMs = clockMs(),
            )
            val corrId = frame.requestId ?: frame.clientRequestId ?: clientReqId
            val deferred = synchronized(rpcLock) {
                val early = earlyResponses.remove(corrId)
                if (early != null) {
                    CompletableDeferred(early)
                } else {
                    CompletableDeferred<Result<String>>().also {
                        pendingRpc[corrId] = PendingRpc(socket.environmentId, it)
                    }
                }
            }
            try {
                withTimeout(timeoutMs) { deferred.await() }.getOrThrow()
            } finally {
                synchronized(rpcLock) { pendingRpc.remove(corrId) }
            }
        }
    }

    // GoatLifecycleParticipant (M1-INT dual-SQLite 0xdead10cc safety)
    override fun willResignActive() {
        runCatching { bridge.willResignActive(clockMs()) }
    }

    override fun didEnterBackground() {
        runCatching { bridge.setActiveSurface(NativeClientSurface.Background, clockMs()) }
        lastQuiesceReport = runCatching {
            bridge.quiesceAndClose(deadlineMs = 1_500L, nowMs = clockMs())
        }.getOrElse {
            NativeClientQuiesceReport(lifecycleGeneration = 0L, safeToSuspend = false, totalOpenConnectionsAfter = 1)
        }
    }

    override fun willEnterForeground() {
        runCatching { bridge.resumeWrites(clockMs()) }
        runCatching { bridge.setActiveSurface(NativeClientSurface.Workspace, clockMs()) }
        scheduleDrain()
    }

    override fun didBecomeActive() {
        runCatching { bridge.resumeWrites(clockMs()) }
        scheduleDrain()
    }

    // GoatMemoryTrimParticipant
    override fun onUiHidden() {
        runCatching { bridge.trimMemory(keepActiveSurface = false) }
    }

    override fun onTrimMemory(androidLevel: Int, severity: MemoryPressureLevel) {
        val keepActive = severity == MemoryPressureLevel.LOW
        runCatching { bridge.trimMemory(keepActiveSurface = keepActive) }
    }

    override fun observeThread(threadId: String): StateFlow<ThreadDetailSnapshot?> =
        threadFlows.computeIfAbsent(threadId) { MutableStateFlow(null) }.asStateFlow()

    override fun observeStreamingDelta(threadId: String): StateFlow<String> =
        deltaFlows.computeIfAbsent(threadId) { MutableStateFlow("") }.asStateFlow()

    private suspend fun runActionRpc(
        method: String,
        params: Map<String, Any?> = emptyMap(),
        environmentId: String? = null,
    ): CoreActionResult = invokeCanonicalRpc(method, params, environmentId).fold(
        onSuccess = { CoreActionResult.Accepted },
        onFailure = { CoreActionResult.Unavailable(it.message ?: "Host RPC '$method' unavailable.") },
    )

    override suspend fun refreshWorkspace(): CoreActionResult =
        runActionRpc("workspace.snapshot")

    override suspend fun submitPairingLink(rawLink: String): CoreActionResult {
        when (val parsed = PairingParser.parsePairingInput(rawLink)) {
            is PairingParseResult.Invalid -> {
                _pairingState.value = PairingState.Failed(parsed.reason)
                return CoreActionResult.Rejected(parsed.reason)
            }
            is PairingParseResult.Valid -> Unit
        }
        val normalized = PairingParser.extractPairingUrlFromQrPayload(rawLink.trim()) ?: rawLink.trim()
        _pairingState.value = PairingState.Submitting(normalized)
        return runActionRpc("pairing.connect", mapOf("url" to normalized)).also { result ->
            _pairingState.value = when (result) {
                CoreActionResult.Accepted -> PairingState.Paired("Host connected")
                is CoreActionResult.Rejected -> PairingState.Failed(result.message)
                is CoreActionResult.Unavailable -> PairingState.Failed(result.reason)
                is CoreActionResult.QueuedOffline -> PairingState.Failed(result.message)
            }
        }
    }

    override suspend fun switchActiveHost(hostId: String): CoreActionResult {
        val res = runActionRpc("host.select", mapOf("environmentId" to hostId), environmentId = hostId)
        if (res == CoreActionResult.Accepted) {
            activeEnvironmentId = hostId
        }
        return res
    }

    override suspend fun reconnectActiveHost(): CoreActionResult =
        runActionRpc("host.reconnect", mapOf("environmentId" to activeEnvironmentId))

    override suspend fun disconnectHost(hostId: String): CoreActionResult =
        runActionRpc("host.disconnect", mapOf("environmentId" to hostId), environmentId = hostId)

    override suspend fun removeHost(hostId: String): CoreActionResult =
        runActionRpc("host.remove", mapOf("environmentId" to hostId), environmentId = hostId)

    override suspend fun launchBotQuickPrompt(botId: String, prompt: String): Pair<CoreActionResult, String?> {
        if (prompt.isBlank()) return CoreActionResult.Rejected("Enter a prompt to launch this bot.") to null
        val res = invokeCanonicalRpc("bot.launch", mapOf("botId" to botId, "prompt" to prompt))
        return res.fold(
            onSuccess = { payload ->
                val tid = runCatching { JSONObject(payload).optString("threadId", "") }.getOrNull()
                    ?.takeIf { it.isNotBlank() }
                CoreActionResult.Accepted to tid
            },
            onFailure = { CoreActionResult.Unavailable(it.message ?: "Bot launch unavailable.") to null },
        )
    }

    override suspend fun createThread(title: String?, botId: String?): Pair<CoreActionResult, String?> {
        val res = invokeCanonicalRpc("thread.create", mapOf("title" to title, "botId" to botId))
        return res.fold(
            onSuccess = { payload ->
                val tid = runCatching { JSONObject(payload).optString("threadId", "") }.getOrNull()
                    ?.takeIf { it.isNotBlank() }
                CoreActionResult.Accepted to tid
            },
            onFailure = { CoreActionResult.Unavailable(it.message ?: "Thread creation unavailable.") to null },
        )
    }

    override suspend fun toggleThreadPin(threadId: String): CoreActionResult =
        runActionRpc("thread.pin.toggle", mapOf("threadId" to threadId))

    override suspend fun setThreadArchived(threadId: String, archived: Boolean): CoreActionResult =
        runActionRpc("thread.archive.set", mapOf("threadId" to threadId, "archived" to archived))

    override suspend fun loadMoreThreads(): CoreActionResult =
        runActionRpc("threads.page")

    override suspend fun respondToInboxItem(itemId: String, approve: Boolean): CoreActionResult =
        runActionRpc("approval.respond", mapOf("itemId" to itemId, "decision" to if (approve) "approve" else "deny"))

    override suspend fun answerInboxQuestion(itemId: String, answer: String): CoreActionResult {
        if (answer.isBlank()) return CoreActionResult.Rejected("Enter an answer before submitting.")
        return runActionRpc("ask.respond", mapOf("itemId" to itemId, "answer" to answer))
    }

    override suspend fun snoozeInboxItem(itemId: String, durationLabel: String): CoreActionResult =
        runActionRpc("inbox.snooze", mapOf("itemId" to itemId, "duration" to durationLabel))

    override suspend fun unsnoozeInboxItem(itemId: String): CoreActionResult =
        runActionRpc("inbox.unsnooze", mapOf("itemId" to itemId))

    override suspend fun markInboxItemRead(itemId: String): CoreActionResult =
        runActionRpc("inbox.read", mapOf("itemId" to itemId))

    override suspend fun markAllInboxRead(): CoreActionResult =
        runActionRpc("inbox.read_all")

    override suspend fun sendMessage(threadId: String, text: String): CoreActionResult {
        if (text.isBlank()) return CoreActionResult.Rejected("Message text cannot be empty.")
        return runActionRpc("thread.send", mapOf("threadId" to threadId, "text" to text))
    }

    override suspend fun sendMessageWithOptions(
        threadId: String,
        text: String,
        selection: ComposerSelection,
        attachments: List<ComposerAttachment>,
    ): CoreActionResult {
        if (text.isBlank() && attachments.isEmpty()) {
            return CoreActionResult.Rejected("Message text cannot be empty.")
        }
        return runActionRpc(
            "thread.send",
            mapOf(
                "threadId" to threadId,
                "text" to text,
                "modelId" to selection.modelId,
                "effort" to selection.effort,
                "mode" to selection.mode,
            ),
        )
    }

    override suspend fun stopThreadRun(threadId: String): CoreActionResult =
        runActionRpc("thread.interrupt", mapOf("threadId" to threadId))

    override suspend fun updateComposerSelection(threadId: String, selection: ComposerSelection): CoreActionResult =
        runActionRpc("thread.composer.update", mapOf("threadId" to threadId, "modelId" to selection.modelId))

    override suspend fun respondToInlineApproval(threadId: String, approvalId: String, approve: Boolean): CoreActionResult =
        runActionRpc(
            "approval.respond",
            mapOf("threadId" to threadId, "approvalId" to approvalId, "decision" to if (approve) "approve" else "deny"),
        )

    override suspend fun answerInlineAsk(threadId: String, askId: String, answer: String): CoreActionResult {
        if (answer.isBlank()) return CoreActionResult.Rejected("Select or type an answer first.")
        return runActionRpc("ask.respond", mapOf("threadId" to threadId, "askId" to askId, "answer" to answer))
    }

    override suspend fun retryOutboxItem(threadId: String, outboxId: String): CoreActionResult =
        runActionRpc("outbox.retry", mapOf("threadId" to threadId, "outboxId" to outboxId))

    override suspend fun cancelOutboxItem(threadId: String, outboxId: String): CoreActionResult =
        runActionRpc("outbox.cancel", mapOf("threadId" to threadId, "outboxId" to outboxId))

    override suspend fun clearThreadUnreadBelow(threadId: String): CoreActionResult = CoreActionResult.Accepted

    override suspend fun updateAppTheme(mode: AppThemeMode): CoreActionResult {
        _preferences.update { it.copy(themeMode = mode) }
        return CoreActionResult.Accepted
    }

    override suspend fun setDynamicColorEnabled(enabled: Boolean): CoreActionResult {
        _preferences.update { it.copy(dynamicColorEnabled = enabled) }
        return CoreActionResult.Accepted
    }

    override suspend fun setNotificationPrivacy(mode: NotificationPrivacyMode): CoreActionResult {
        _preferences.update { it.copy(notificationPrivacy = mode) }
        return CoreActionResult.Accepted
    }

    override suspend fun clearVolatileCache(): CoreActionResult {
        bridge.trimMemory(keepActiveSurface = true)
        _workspace.update {
            it.copy(
                cacheSummary = it.cacheSummary.copy(
                    volatileBytes = 0L,
                    cachedThreadsCount = 0,
                    cachedMessagesCount = 0,
                    durableMetadataPreserved = true,
                    lastClearedLabel = "Just now",
                ),
            )
        }
        return CoreActionResult.Accepted
    }

    // M4-A Developer Surfaces
    override suspend fun loadDiffSnapshot(threadId: String?, scope: DiffScope) = liveLoadDiffSnapshot(threadId, scope)
    override suspend fun loadDiffFile(threadId: String?, scope: DiffScope, path: String) = liveLoadDiffFile(threadId, scope, path)
    override suspend fun toggleDiffFileReviewed(threadId: String?, scope: DiffScope, path: String) = liveToggleDiffFileReviewed(threadId, scope, path)
    override suspend fun loadDiffReviewComments(threadId: String?, path: String) = liveLoadDiffReviewComments(threadId, path)
    override suspend fun loadFilesSnapshot(threadId: String?, dirPath: String) = liveLoadFilesSnapshot(threadId, dirPath)
    override suspend fun setDirectoryExpanded(threadId: String?, dirPath: String, expanded: Boolean) = liveSetDirectoryExpanded(threadId, dirPath, expanded)
    override suspend fun loadFilePreview(threadId: String?, path: String, startLine: Int, endLine: Int) = liveLoadFilePreview(threadId, path, startLine, endLine)
    override suspend fun searchFiles(threadId: String?, query: String, limit: Int) = liveSearchFiles(threadId, query, limit)
    override suspend fun invalidateFilePath(threadId: String?, path: String) = liveInvalidateFilePath(threadId, path)
    override suspend fun loadTerminalSnapshot(threadId: String?) = liveLoadTerminalSnapshot(threadId)
    override suspend fun selectTerminalSession(sessionId: String) = liveSelectTerminalSession(sessionId)
    override suspend fun createTerminalSession(threadId: String?, cwd: String?, title: String?) = liveCreateTerminalSession(threadId, cwd, title)
    override suspend fun sendTerminalInput(sessionId: String, input: String) = liveSendTerminalInput(sessionId, input)
    override suspend fun clearTerminalScrollback(sessionId: String) = liveClearTerminalScrollback(sessionId)
    override suspend fun reconnectTerminalSession(sessionId: String) = liveReconnectTerminalSession(sessionId)
    override suspend fun closeTerminalSession(sessionId: String) = liveCloseTerminalSession(sessionId)
    override suspend fun loadPullRequests(filter: PrFilter) = liveLoadPullRequests(filter)
    override suspend fun loadPullRequestDetail(prId: String) = liveLoadPullRequestDetail(prId)
    override suspend fun setPullRequestWatched(prId: String, watched: Boolean) = liveSetPullRequestWatched(prId, watched)
    override suspend fun performPullRequestAction(prId: String, action: PrActionKind) = livePerformPullRequestAction(prId, action)

    companion object {
        private const val MAX_DRAIN_BATCHES_PER_PASS = 64
        private const val MAX_EARLY_RPC_RESPONSES = 128
    }
}
