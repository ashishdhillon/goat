package si.goat.mobile.core

import org.json.JSONObject
import si.goat.mobile.core.LiveGoatCoreClientDevParsers.parseDiffFileDetail
import si.goat.mobile.core.LiveGoatCoreClientDevParsers.parseDiffSnapshot
import si.goat.mobile.core.LiveGoatCoreClientDevParsers.parseFilePreview
import si.goat.mobile.core.LiveGoatCoreClientDevParsers.parseFileSearchMatches
import si.goat.mobile.core.LiveGoatCoreClientDevParsers.parseFilesSnapshot
import si.goat.mobile.core.LiveGoatCoreClientDevParsers.parsePrDetail
import si.goat.mobile.core.LiveGoatCoreClientDevParsers.parsePrSnapshot
import si.goat.mobile.core.LiveGoatCoreClientDevParsers.parsePrSummary
import si.goat.mobile.core.LiveGoatCoreClientDevParsers.parseReviewComments
import si.goat.mobile.core.LiveGoatCoreClientDevParsers.parseTerminalSession
import si.goat.mobile.core.LiveGoatCoreClientDevParsers.parseTerminalSnapshot

/**
 * M4-A Developer Surface RPC bridge for [LiveGoatCoreClient].
 *
 * Uses strictly canonical `goat2-contracts::ClientFrame` `snake_case` wire tags (fixing the 4
 * non-existent names `terminal.list`, `files.list`, `diff.snapshot`, `pr.list`).
 */
internal class LiveGoatCoreClientDevSurfaces(
    private val performRpc: suspend (
        environmentId: String?,
        method: String,
        params: JSONObject,
        clientRequestId: String?,
    ) -> CoreValueResult<String>,
    private val subscribeTopic: (
        scopeId: String,
        environmentId: String?,
        topic: String,
        params: JSONObject?,
    ) -> Boolean,
) {
    suspend fun loadDiffSnapshot(threadId: String?, scope: DiffScope): CoreValueResult<DiffSnapshot> {
        val parsed = threadId?.let { HostScopedThreadId.parse(it) }
        val params = JSONObject().apply {
            if (parsed != null && parsed.threadId.isNotEmpty()) put("threadId", parsed.threadId)
            put(
                "scope",
                when (scope) {
                    DiffScope.WORKING_TREE -> "working_tree"
                    DiffScope.STAGED -> "staged"
                    DiffScope.BRANCH_BASE -> "branch_base"
                },
            )
        }
        return mapRpc(parsed?.environmentId?.ifBlank { null }, METHOD_VCS_DIFF, params) {
            parseDiffSnapshot(it, scope)
        }
    }

    suspend fun loadDiffFile(threadId: String?, scope: DiffScope, path: String): CoreValueResult<DiffFileDetail> {
        val parsed = threadId?.let { HostScopedThreadId.parse(it) }
        val params = JSONObject().apply {
            if (parsed != null && parsed.threadId.isNotEmpty()) put("threadId", parsed.threadId)
            put("path", path)
            put("scope", scope.name.lowercase())
        }
        return mapRpc(parsed?.environmentId?.ifBlank { null }, METHOD_VCS_DIFF_FILE_CONTENTS, params) {
            parseDiffFileDetail(it, path)
        }
    }

    suspend fun toggleDiffFileReviewed(threadId: String?, scope: DiffScope, path: String): CoreValueResult<Boolean> {
        val parsed = threadId?.let { HostScopedThreadId.parse(it) }
        val params = JSONObject().apply {
            if (parsed != null && parsed.threadId.isNotEmpty()) put("threadId", parsed.threadId)
            put("path", path)
            put("scope", scope.name.lowercase())
            put("viewed", true)
        }
        return mapRpc(parsed?.environmentId?.ifBlank { null }, METHOD_PR_SET_FILE_VIEWED, params) { raw ->
            runCatching { JSONObject(raw).optBoolean("viewed", true) }.getOrDefault(true)
        }
    }

    suspend fun loadDiffReviewComments(threadId: String?, path: String): CoreValueResult<List<PrReviewCommentItem>> {
        val parsed = threadId?.let { HostScopedThreadId.parse(it) }
        val params = JSONObject().apply {
            if (parsed != null && parsed.threadId.isNotEmpty()) put("threadId", parsed.threadId)
            put("path", path)
        }
        return mapRpc(parsed?.environmentId?.ifBlank { null }, METHOD_PR_GET, params) {
            parseReviewComments(it, path)
        }
    }

    suspend fun loadFilesSnapshot(threadId: String?, dirPath: String): CoreValueResult<FilesSnapshot> {
        val parsed = threadId?.let { HostScopedThreadId.parse(it) }
        val params = JSONObject().apply {
            if (parsed != null && parsed.threadId.isNotEmpty()) put("threadId", parsed.threadId)
            put("path", dirPath)
        }
        return mapRpc(parsed?.environmentId?.ifBlank { null }, METHOD_WORKSPACE_LIST_ENTRIES, params) {
            parseFilesSnapshot(it)
        }
    }

    suspend fun loadFilePreview(
        threadId: String?,
        path: String,
        startLine: Int,
        endLine: Int,
    ): CoreValueResult<FilePreviewResult> {
        val parsed = threadId?.let { HostScopedThreadId.parse(it) }
        val params = JSONObject().apply {
            if (parsed != null && parsed.threadId.isNotEmpty()) put("threadId", parsed.threadId)
            put("path", path)
            put("startLine", startLine)
            put("endLine", endLine)
        }
        return mapRpc(parsed?.environmentId?.ifBlank { null }, METHOD_WORKSPACE_READ_FILE, params) {
            parseFilePreview(it, path, startLine, endLine)
        }
    }

    suspend fun searchFiles(
        threadId: String?,
        query: String,
        limit: Int,
    ): CoreValueResult<List<FileSearchMatchItem>> {
        val parsed = threadId?.let { HostScopedThreadId.parse(it) }
        val params = JSONObject().apply {
            if (parsed != null && parsed.threadId.isNotEmpty()) put("threadId", parsed.threadId)
            put("query", query)
            put("limit", limit)
        }
        return mapRpc(parsed?.environmentId?.ifBlank { null }, METHOD_WORKSPACE_SEARCH_ENTRIES, params) {
            parseFileSearchMatches(it)
        }
    }

    suspend fun loadTerminalSnapshot(threadId: String?): CoreValueResult<TerminalSnapshot> {
        val parsed = threadId?.let { HostScopedThreadId.parse(it) }
        val params = JSONObject().apply {
            if (parsed != null && parsed.threadId.isNotEmpty()) put("threadId", parsed.threadId)
        }
        return mapRpc(parsed?.environmentId?.ifBlank { null }, METHOD_TERMINAL_LIST, params) {
            parseTerminalSnapshot(it)
        }
    }

    suspend fun selectTerminalSession(sessionId: String): CoreValueResult<TerminalSnapshot> {
        val subscribed = subscribeTopic(
            "terminal:$sessionId",
            null,
            TOPIC_SUBSCRIBE_TERMINAL,
            JSONObject().apply { put("terminalId", sessionId) },
        )
        if (!subscribed) {
            return CoreValueResult.Failure("Host is not connected.", isUnavailable = true)
        }
        return loadTerminalSnapshot(null)
    }

    suspend fun createTerminalSession(
        threadId: String?,
        cwd: String?,
        title: String?,
    ): CoreValueResult<TerminalSessionItem> {
        val parsed = threadId?.let { HostScopedThreadId.parse(it) }
        val params = JSONObject().apply {
            if (parsed != null && parsed.threadId.isNotEmpty()) put("threadId", parsed.threadId)
            if (!cwd.isNullOrBlank()) put("cwd", cwd)
            if (!title.isNullOrBlank()) put("title", title)
        }
        return mapRpc(parsed?.environmentId?.ifBlank { null }, METHOD_TERMINAL_OPEN, params) {
            parseTerminalSession(it, cwd ?: "~", title ?: "Shell")
        }
    }

    suspend fun sendTerminalInput(sessionId: String, input: String): CoreValueResult<TerminalSessionItem> {
        val params = JSONObject().apply {
            put("terminalId", sessionId)
            put("data", input)
        }
        return mapRpc(null, METHOD_TERMINAL_INPUT, params) {
            parseTerminalSession(it, "~", sessionId)
        }
    }

    suspend fun clearTerminalScrollback(sessionId: String): CoreValueResult<TerminalSessionItem> {
        val params = JSONObject().apply { put("terminalId", sessionId) }
        return mapRpc(null, METHOD_TERMINAL_CLEAR, params) {
            parseTerminalSession(it, "~", sessionId)
        }
    }

    suspend fun reconnectTerminalSession(sessionId: String): CoreValueResult<TerminalSessionItem> {
        val params = JSONObject().apply { put("terminalId", sessionId) }
        return mapRpc(null, METHOD_TERMINAL_RESTART, params) {
            parseTerminalSession(it, "~", sessionId)
        }
    }

    suspend fun closeTerminalSession(sessionId: String): CoreValueResult<TerminalSnapshot> {
        val params = JSONObject().apply { put("terminalId", sessionId) }
        return when (val res = performRpc(null, METHOD_TERMINAL_CLOSE, params, null)) {
            is CoreValueResult.Failure -> res
            is CoreValueResult.Success -> loadTerminalSnapshot(null)
        }
    }

    suspend fun loadPullRequests(filter: PrFilter): CoreValueResult<PrSnapshot> {
        val params = JSONObject().apply {
            filter.state?.let { put("state", it.name.lowercase()) }
            filter.repo?.let { put("repo", it) }
            if (filter.watchedOnly) put("watchedOnly", true)
            filter.searchQuery?.takeIf { it.isNotBlank() }?.let { put("query", it) }
        }
        return mapRpc(null, METHOD_PR_LIST, params) { parsePrSnapshot(it, filter) }
    }

    suspend fun loadPullRequestDetail(prId: String): CoreValueResult<PrDetailItem> {
        val params = JSONObject().apply { put("prId", prId) }
        return mapRpc(null, METHOD_PR_GET, params) { parsePrDetail(it, prId) }
    }

    suspend fun setPullRequestWatched(prId: String, watched: Boolean): CoreValueResult<PrSummaryItem> {
        val params = JSONObject().apply {
            put("prId", prId)
            put("watched", watched)
        }
        return mapRpc(null, METHOD_PR_WATCH, params) { parsePrSummary(it, prId, watched) }
    }

    suspend fun performPullRequestAction(prId: String, action: PrActionKind): CoreValueResult<PrDetailItem> {
        val params = JSONObject().apply {
            put("prId", prId)
            put("expectedHeadSha", action.expectedHeadSha)
            when (action) {
                is PrActionKind.Merge -> {
                    put("action", "merge")
                    put("mergeMethod", action.method.name.lowercase())
                }
                is PrActionKind.Approve -> put("action", "approve")
                is PrActionKind.RequestChanges -> {
                    put("action", "request_changes")
                    put("body", action.body)
                }
                is PrActionKind.Close -> put("action", "close")
                is PrActionKind.Reopen -> put("action", "reopen")
            }
        }
        return mapRpc(null, METHOD_PR_RUN_ACTION, params) { parsePrDetail(it, prId) }
    }

    private suspend inline fun <T> mapRpc(
        envId: String?,
        method: String,
        params: JSONObject,
        parse: (String) -> T,
    ): CoreValueResult<T> = when (val res = performRpc(envId, method, params, null)) {
        is CoreValueResult.Failure -> res
        is CoreValueResult.Success -> CoreValueResult.Success(parse(res.value))
    }

    companion object {
        const val METHOD_VCS_DIFF: String = "vcs_diff"
        const val METHOD_VCS_DIFF_FILE_CONTENTS: String = "vcs_diff_file_contents"
        const val METHOD_PR_SET_FILE_VIEWED: String = "pull_request_set_file_viewed"
        const val METHOD_WORKSPACE_LIST_ENTRIES: String = "workspace_list_entries"
        const val METHOD_WORKSPACE_READ_FILE: String = "workspace_read_file"
        const val METHOD_WORKSPACE_SEARCH_ENTRIES: String = "workspace_search_entries"
        const val METHOD_TERMINAL_LIST: String = "terminal_list"
        const val TOPIC_SUBSCRIBE_TERMINAL: String = "subscribe_terminal"
        const val METHOD_TERMINAL_OPEN: String = "terminal_open"
        const val METHOD_TERMINAL_INPUT: String = "terminal_input"
        const val METHOD_TERMINAL_CLEAR: String = "terminal_clear"
        const val METHOD_TERMINAL_RESTART: String = "terminal_restart"
        const val METHOD_TERMINAL_CLOSE: String = "terminal_close"
        const val METHOD_PR_LIST: String = "pull_request_list"
        const val METHOD_PR_GET: String = "pull_request_get"
        const val METHOD_PR_WATCH: String = "watch_thread_pull_request"
        const val METHOD_PR_RUN_ACTION: String = "pull_request_run_action"
    }
}
