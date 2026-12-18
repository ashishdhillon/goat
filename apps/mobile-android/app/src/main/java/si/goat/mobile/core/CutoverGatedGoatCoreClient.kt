package si.goat.mobile.core

import kotlinx.coroutines.flow.StateFlow
import si.goat.mobile.CutoverMigrationState

/**
 * Wraps any [GoatCoreClient] behind the startup cutover migration gate (1:1 mirror of iOS SSOT
 * `CutoverGatedGoatCoreClient.swift`), preventing remote/host operations from reading credentials
 * before `LegacyExpoSecureStoreMigrator` finishes cleanly.
 *
 * Local-only appearance/notification preferences and volatile cache clears remain available so
 * users can recover or adjust UI settings even while cutover requires retry.
 */
class CutoverGatedGoatCoreClient(
    private val underlyingProvider: () -> GoatCoreClient,
    private val cutoverStateFlow: StateFlow<CutoverMigrationState>,
    private val awaitCutoverSettlement: suspend () -> CutoverMigrationState = { cutoverStateFlow.value },
) : GoatCoreClient {

    constructor(
        underlying: GoatCoreClient,
        cutoverStateFlow: StateFlow<CutoverMigrationState>,
        awaitCutoverSettlement: suspend () -> CutoverMigrationState = { cutoverStateFlow.value },
    ) : this(
        underlyingProvider = { underlying },
        cutoverStateFlow = cutoverStateFlow,
        awaitCutoverSettlement = awaitCutoverSettlement,
    )

    private val underlying: GoatCoreClient
        get() = underlyingProvider()

    override val penChannel: PenChannel
        get() = underlying.penChannel

    override val workspace: StateFlow<WorkspaceSnapshot>
        get() = underlying.workspace

    override val pairingState: StateFlow<PairingState>
        get() = underlying.pairingState

    override val preferences: StateFlow<AppPreferences>
        get() = underlying.preferences

    val underlyingClient: GoatCoreClient
        get() = underlying

    override fun observeThread(threadId: String): StateFlow<ThreadDetailSnapshot?> =
        underlying.observeThread(threadId)

    override fun observeStreamingDelta(threadId: String): StateFlow<String> =
        underlying.observeStreamingDelta(threadId)

    private suspend fun blockedReason(operation: String): String? {
        val current = when (val immediate = cutoverStateFlow.value) {
            is CutoverMigrationState.Pending,
            is CutoverMigrationState.Running,
            -> awaitCutoverSettlement()
            else -> immediate
        }
        return when (current) {
            is CutoverMigrationState.NoLegacyData,
            is CutoverMigrationState.Completed,
            -> null
            is CutoverMigrationState.Pending,
            is CutoverMigrationState.Running,
            -> "Secure credential migration is still running before $operation."
            is CutoverMigrationState.Incomplete ->
                "Credential cutover migration is incomplete (${current.report.failures.size} key(s) pending). Retry migration before $operation."
            is CutoverMigrationState.Failed ->
                "Credential cutover migration failed (${current.errorCategory}). Retry migration before $operation."
        }
    }

    private suspend inline fun guardAction(
        operation: String,
        block: () -> CoreActionResult,
    ): CoreActionResult {
        blockedReason(operation)?.let { return CoreActionResult.Unavailable(it) }
        return block()
    }

    private suspend inline fun <T> guardValue(
        operation: String,
        block: () -> CoreValueResult<T>,
    ): CoreValueResult<T> {
        blockedReason(operation)?.let { return CoreValueResult.Failure(it, isUnavailable = true) }
        return block()
    }

    override suspend fun refreshWorkspace(): CoreActionResult =
        guardAction("refreshing workspace") { underlying.refreshWorkspace() }

    override suspend fun submitPairingLink(rawLink: String): CoreActionResult =
        guardAction("pairing a host") { underlying.submitPairingLink(rawLink) }

    override suspend fun switchActiveHost(hostId: String): CoreActionResult =
        guardAction("switching active host") { underlying.switchActiveHost(hostId) }

    override suspend fun reconnectActiveHost(): CoreActionResult =
        guardAction("reconnecting active host") { underlying.reconnectActiveHost() }

    override suspend fun disconnectHost(hostId: String): CoreActionResult =
        guardAction("disconnecting host") { underlying.disconnectHost(hostId) }

    override suspend fun removeHost(hostId: String): CoreActionResult =
        guardAction("removing host") { underlying.removeHost(hostId) }

    override suspend fun launchBotQuickPrompt(botId: String, prompt: String): Pair<CoreActionResult, String?> {
        blockedReason("launching bot prompt")?.let { return CoreActionResult.Unavailable(it) to null }
        return underlying.launchBotQuickPrompt(botId, prompt)
    }

    override suspend fun createThread(title: String?, botId: String?): Pair<CoreActionResult, String?> {
        blockedReason("creating thread")?.let { return CoreActionResult.Unavailable(it) to null }
        return underlying.createThread(title, botId)
    }

    override suspend fun toggleThreadPin(threadId: String): CoreActionResult =
        guardAction("pinning thread") { underlying.toggleThreadPin(threadId) }

    override suspend fun setThreadArchived(threadId: String, archived: Boolean): CoreActionResult =
        guardAction("archiving thread") { underlying.setThreadArchived(threadId, archived) }

    override suspend fun loadMoreThreads(): CoreActionResult =
        guardAction("loading more threads") { underlying.loadMoreThreads() }

    override suspend fun respondToInboxItem(itemId: String, approve: Boolean): CoreActionResult =
        guardAction("responding to approval") { underlying.respondToInboxItem(itemId, approve) }

    override suspend fun answerInboxQuestion(itemId: String, answer: String): CoreActionResult =
        guardAction("answering inbox question") { underlying.answerInboxQuestion(itemId, answer) }

    override suspend fun snoozeInboxItem(itemId: String, durationLabel: String): CoreActionResult =
        guardAction("snoozing inbox item") { underlying.snoozeInboxItem(itemId, durationLabel) }

    override suspend fun unsnoozeInboxItem(itemId: String): CoreActionResult =
        guardAction("unsnoozing inbox item") { underlying.unsnoozeInboxItem(itemId) }

    override suspend fun markInboxItemRead(itemId: String): CoreActionResult =
        guardAction("marking inbox item read") { underlying.markInboxItemRead(itemId) }

    override suspend fun markAllInboxRead(): CoreActionResult =
        guardAction("marking inbox read") { underlying.markAllInboxRead() }

    override suspend fun sendMessage(threadId: String, text: String): CoreActionResult =
        guardAction("sending message") { underlying.sendMessage(threadId, text) }

    override suspend fun sendMessageWithOptions(
        threadId: String,
        text: String,
        selection: ComposerSelection,
        attachments: List<ComposerAttachment>,
    ): CoreActionResult = guardAction("sending message") {
        underlying.sendMessageWithOptions(threadId, text, selection, attachments)
    }

    override suspend fun stopThreadRun(threadId: String): CoreActionResult =
        guardAction("stopping thread run") { underlying.stopThreadRun(threadId) }

    override suspend fun updateComposerSelection(
        threadId: String,
        selection: ComposerSelection,
    ): CoreActionResult = guardAction("updating model selection") {
        underlying.updateComposerSelection(threadId, selection)
    }

    override suspend fun respondToInlineApproval(
        threadId: String,
        approvalId: String,
        approve: Boolean,
    ): CoreActionResult = guardAction("responding to inline approval") {
        underlying.respondToInlineApproval(threadId, approvalId, approve)
    }

    override suspend fun answerInlineAsk(
        threadId: String,
        askId: String,
        answer: String,
    ): CoreActionResult = guardAction("answering inline question") {
        underlying.answerInlineAsk(threadId, askId, answer)
    }

    override suspend fun retryOutboxItem(threadId: String, outboxId: String): CoreActionResult =
        guardAction("retrying outbox item") { underlying.retryOutboxItem(threadId, outboxId) }

    override suspend fun cancelOutboxItem(threadId: String, outboxId: String): CoreActionResult =
        guardAction("canceling outbox item") { underlying.cancelOutboxItem(threadId, outboxId) }

    override suspend fun clearThreadUnreadBelow(threadId: String): CoreActionResult =
        underlying.clearThreadUnreadBelow(threadId)

    override suspend fun updateAppTheme(mode: AppThemeMode): CoreActionResult =
        underlying.updateAppTheme(mode)

    override suspend fun setDynamicColorEnabled(enabled: Boolean): CoreActionResult =
        underlying.setDynamicColorEnabled(enabled)

    override suspend fun setNotificationPrivacy(mode: NotificationPrivacyMode): CoreActionResult =
        underlying.setNotificationPrivacy(mode)

    override suspend fun clearVolatileCache(): CoreActionResult =
        underlying.clearVolatileCache()

    override suspend fun loadDiffSnapshot(threadId: String?, scope: DiffScope): CoreValueResult<DiffSnapshot> =
        guardValue("loading diff snapshot") { underlying.loadDiffSnapshot(threadId, scope) }

    override suspend fun loadDiffFile(
        threadId: String?,
        scope: DiffScope,
        path: String,
    ): CoreValueResult<DiffFileDetail> = guardValue("loading diff file") {
        underlying.loadDiffFile(threadId, scope, path)
    }

    override suspend fun toggleDiffFileReviewed(
        threadId: String?,
        scope: DiffScope,
        path: String,
    ): CoreValueResult<Boolean> = guardValue("toggling diff reviewed") {
        underlying.toggleDiffFileReviewed(threadId, scope, path)
    }

    override suspend fun loadDiffReviewComments(
        threadId: String?,
        path: String,
    ): CoreValueResult<List<PrReviewCommentItem>> = guardValue("loading diff review comments") {
        underlying.loadDiffReviewComments(threadId, path)
    }

    override suspend fun loadFilesSnapshot(threadId: String?, dirPath: String): CoreValueResult<FilesSnapshot> =
        guardValue("loading files") { underlying.loadFilesSnapshot(threadId, dirPath) }

    override suspend fun setDirectoryExpanded(
        threadId: String?,
        dirPath: String,
        expanded: Boolean,
    ): CoreValueResult<FilesSnapshot> = guardValue("expanding directory") {
        underlying.setDirectoryExpanded(threadId, dirPath, expanded)
    }

    override suspend fun loadFilePreview(
        threadId: String?,
        path: String,
        startLine: Int,
        endLine: Int,
    ): CoreValueResult<FilePreviewResult> = guardValue("loading file preview") {
        underlying.loadFilePreview(threadId, path, startLine, endLine)
    }

    override suspend fun searchFiles(
        threadId: String?,
        query: String,
        limit: Int,
    ): CoreValueResult<List<FileSearchMatchItem>> = guardValue("searching files") {
        underlying.searchFiles(threadId, query, limit)
    }

    override suspend fun invalidateFilePath(threadId: String?, path: String): CoreValueResult<FilesSnapshot> =
        guardValue("refreshing file path") { underlying.invalidateFilePath(threadId, path) }

    override suspend fun loadTerminalSnapshot(threadId: String?): CoreValueResult<TerminalSnapshot> =
        guardValue("loading terminal") { underlying.loadTerminalSnapshot(threadId) }

    override suspend fun selectTerminalSession(sessionId: String): CoreValueResult<TerminalSnapshot> =
        guardValue("selecting terminal session") { underlying.selectTerminalSession(sessionId) }

    override suspend fun createTerminalSession(
        threadId: String?,
        cwd: String?,
        title: String?,
    ): CoreValueResult<TerminalSessionItem> = guardValue("creating terminal session") {
        underlying.createTerminalSession(threadId, cwd, title)
    }

    override suspend fun sendTerminalInput(
        sessionId: String,
        input: String,
    ): CoreValueResult<TerminalSessionItem> = guardValue("sending terminal input") {
        underlying.sendTerminalInput(sessionId, input)
    }

    override suspend fun clearTerminalScrollback(sessionId: String): CoreValueResult<TerminalSessionItem> =
        guardValue("clearing terminal scrollback") { underlying.clearTerminalScrollback(sessionId) }

    override suspend fun reconnectTerminalSession(sessionId: String): CoreValueResult<TerminalSessionItem> =
        guardValue("reconnecting terminal") { underlying.reconnectTerminalSession(sessionId) }

    override suspend fun closeTerminalSession(sessionId: String): CoreValueResult<TerminalSnapshot> =
        guardValue("closing terminal session") { underlying.closeTerminalSession(sessionId) }

    override suspend fun loadPullRequests(filter: PrFilter): CoreValueResult<PrSnapshot> =
        guardValue("loading pull requests") { underlying.loadPullRequests(filter) }

    override suspend fun loadPullRequestDetail(prId: String): CoreValueResult<PrDetailItem> =
        guardValue("loading pull request detail") { underlying.loadPullRequestDetail(prId) }

    override suspend fun setPullRequestWatched(prId: String, watched: Boolean): CoreValueResult<PrSummaryItem> =
        guardValue("updating pull request watch") { underlying.setPullRequestWatched(prId, watched) }

    override suspend fun performPullRequestAction(
        prId: String,
        action: PrActionKind,
    ): CoreValueResult<PrDetailItem> = guardValue("performing pull request action") {
        underlying.performPullRequestAction(prId, action)
    }
}
