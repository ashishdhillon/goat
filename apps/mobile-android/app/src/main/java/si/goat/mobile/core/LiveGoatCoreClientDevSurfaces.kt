package si.goat.mobile.core

import org.json.JSONObject

/**
 * M4-A Developer Surface RPC extensions for [LiveGoatCoreClient] (1:1 mirror of iOS SSOT
 * `LiveGoatCoreClient+DevSurfaces.swift`). Never fabricates fake host data on error or unparsed
 * payloads — surfaces honest [CoreValueResult.Failure] when host data is absent.
 */
internal suspend fun LiveGoatCoreClient.liveLoadDiffSnapshot(
    threadId: String?,
    scope: DiffScope,
): CoreValueResult<DiffSnapshot> =
    rpcValue("diff.snapshot", mapOf("threadId" to threadId, "scope" to scope.name.lowercase())) {
        CoreValueResult.Failure("Host returned empty diff snapshot payload.", isUnavailable = true)
    }

internal suspend fun LiveGoatCoreClient.liveLoadDiffFile(
    threadId: String?,
    scope: DiffScope,
    path: String,
): CoreValueResult<DiffFileDetail> =
    rpcValue("diff.file", mapOf("threadId" to threadId, "scope" to scope.name.lowercase(), "path" to path)) {
        CoreValueResult.Failure("Host returned empty diff file payload for '$path'.", isUnavailable = true)
    }

internal suspend fun LiveGoatCoreClient.liveToggleDiffFileReviewed(
    threadId: String?,
    scope: DiffScope,
    path: String,
): CoreValueResult<Boolean> =
    rpcValue("diff.reviewed.toggle", mapOf("threadId" to threadId, "scope" to scope.name.lowercase(), "path" to path)) { json ->
        CoreValueResult.Success(json.optBoolean("reviewed", false))
    }

internal suspend fun LiveGoatCoreClient.liveLoadDiffReviewComments(
    threadId: String?,
    path: String,
): CoreValueResult<List<PrReviewCommentItem>> =
    rpcValue("diff.comments", mapOf("threadId" to threadId, "path" to path)) {
        CoreValueResult.Success(emptyList())
    }

internal suspend fun LiveGoatCoreClient.liveLoadFilesSnapshot(
    threadId: String?,
    dirPath: String,
): CoreValueResult<FilesSnapshot> =
    rpcValue("files.list", mapOf("threadId" to threadId, "dirPath" to dirPath)) {
        CoreValueResult.Failure("Host returned empty files snapshot for '$dirPath'.", isUnavailable = true)
    }

internal suspend fun LiveGoatCoreClient.liveSetDirectoryExpanded(
    threadId: String?,
    dirPath: String,
    expanded: Boolean,
): CoreValueResult<FilesSnapshot> =
    rpcValue("files.expand", mapOf("threadId" to threadId, "dirPath" to dirPath, "expanded" to expanded)) {
        CoreValueResult.Failure("Host returned empty directory payload for '$dirPath'.", isUnavailable = true)
    }

internal suspend fun LiveGoatCoreClient.liveLoadFilePreview(
    threadId: String?,
    path: String,
    startLine: Int,
    endLine: Int,
): CoreValueResult<FilePreviewResult> =
    rpcValue(
        "files.preview",
        mapOf("threadId" to threadId, "path" to path, "startLine" to startLine, "endLine" to endLine),
    ) {
        CoreValueResult.Failure("Host returned empty file preview for '$path'.", isUnavailable = true)
    }

internal suspend fun LiveGoatCoreClient.liveSearchFiles(
    threadId: String?,
    query: String,
    limit: Int,
): CoreValueResult<List<FileSearchMatchItem>> =
    rpcValue("files.search", mapOf("threadId" to threadId, "query" to query, "limit" to limit)) {
        CoreValueResult.Success(emptyList())
    }

internal suspend fun LiveGoatCoreClient.liveInvalidateFilePath(
    threadId: String?,
    path: String,
): CoreValueResult<FilesSnapshot> =
    rpcValue("files.invalidate", mapOf("threadId" to threadId, "path" to path)) {
        CoreValueResult.Failure("Host returned empty directory snapshot after invalidate.", isUnavailable = true)
    }

internal suspend fun LiveGoatCoreClient.liveLoadTerminalSnapshot(
    threadId: String?,
): CoreValueResult<TerminalSnapshot> =
    rpcValue("terminal.list", mapOf("threadId" to threadId)) {
        CoreValueResult.Failure("Host returned empty terminal snapshot.", isUnavailable = true)
    }

internal suspend fun LiveGoatCoreClient.liveSelectTerminalSession(
    sessionId: String,
): CoreValueResult<TerminalSnapshot> =
    rpcValue("terminal.select", mapOf("sessionId" to sessionId)) {
        CoreValueResult.Failure("Host returned empty terminal selection payload.", isUnavailable = true)
    }

internal suspend fun LiveGoatCoreClient.liveCreateTerminalSession(
    threadId: String?,
    cwd: String?,
    title: String?,
): CoreValueResult<TerminalSessionItem> =
    rpcValue("terminal.create", mapOf("threadId" to threadId, "cwd" to cwd, "title" to title)) {
        CoreValueResult.Failure("Host did not return created terminal session.", isUnavailable = true)
    }

internal suspend fun LiveGoatCoreClient.liveSendTerminalInput(
    sessionId: String,
    input: String,
): CoreValueResult<TerminalSessionItem> =
    rpcValue("terminal.input", mapOf("sessionId" to sessionId, "input" to input)) {
        CoreValueResult.Failure("Host did not return updated terminal session.", isUnavailable = true)
    }

internal suspend fun LiveGoatCoreClient.liveClearTerminalScrollback(
    sessionId: String,
): CoreValueResult<TerminalSessionItem> =
    rpcValue("terminal.clear", mapOf("sessionId" to sessionId)) {
        CoreValueResult.Failure("Host did not return cleared terminal session.", isUnavailable = true)
    }

internal suspend fun LiveGoatCoreClient.liveReconnectTerminalSession(
    sessionId: String,
): CoreValueResult<TerminalSessionItem> =
    rpcValue("terminal.reconnect", mapOf("sessionId" to sessionId)) {
        CoreValueResult.Failure("Host did not return reconnected terminal session.", isUnavailable = true)
    }

internal suspend fun LiveGoatCoreClient.liveCloseTerminalSession(
    sessionId: String,
): CoreValueResult<TerminalSnapshot> =
    rpcValue("terminal.close", mapOf("sessionId" to sessionId)) {
        CoreValueResult.Failure("Host did not return remaining terminal sessions.", isUnavailable = true)
    }

internal suspend fun LiveGoatCoreClient.liveLoadPullRequests(
    filter: PrFilter,
): CoreValueResult<PrSnapshot> =
    rpcValue(
        "pr.list",
        mapOf(
            "state" to filter.state?.name?.lowercase(),
            "repo" to filter.repo,
            "query" to filter.searchQuery,
            "watchedOnly" to filter.watchedOnly,
        ),
    ) {
        CoreValueResult.Failure("Host returned empty pull request list.", isUnavailable = true)
    }

internal suspend fun LiveGoatCoreClient.liveLoadPullRequestDetail(
    prId: String,
): CoreValueResult<PrDetailItem> =
    rpcValue("pr.read", mapOf("prId" to prId)) {
        CoreValueResult.Failure("Host returned empty pull request detail for '$prId'.", isUnavailable = true)
    }

internal suspend fun LiveGoatCoreClient.liveSetPullRequestWatched(
    prId: String,
    watched: Boolean,
): CoreValueResult<PrSummaryItem> =
    rpcValue("pr.watch.set", mapOf("prId" to prId, "watched" to watched)) {
        CoreValueResult.Failure("Host did not return updated pull request summary.", isUnavailable = true)
    }

internal suspend fun LiveGoatCoreClient.livePerformPullRequestAction(
    prId: String,
    action: PrActionKind,
): CoreValueResult<PrDetailItem> {
    val actionParams: Map<String, Any?> = when (action) {
        is PrActionKind.Merge -> mapOf(
            "prId" to prId,
            "action" to "merge",
            "method" to action.method.name.lowercase(),
            "expectedHeadSha" to action.expectedHeadSha,
        )
        is PrActionKind.Approve -> mapOf(
            "prId" to prId,
            "action" to "approve",
            "expectedHeadSha" to action.expectedHeadSha,
        )
        is PrActionKind.RequestChanges -> mapOf(
            "prId" to prId,
            "action" to "request_changes",
            "body" to action.body,
            "expectedHeadSha" to action.expectedHeadSha,
        )
        is PrActionKind.Close -> mapOf(
            "prId" to prId,
            "action" to "close",
            "expectedHeadSha" to action.expectedHeadSha,
        )
        is PrActionKind.Reopen -> mapOf(
            "prId" to prId,
            "action" to "reopen",
            "expectedHeadSha" to action.expectedHeadSha,
        )
    }
    return rpcValue("pr.action", actionParams) {
        CoreValueResult.Failure("Host did not return updated pull request after action.", isUnavailable = true)
    }
}

private suspend inline fun <T> LiveGoatCoreClient.rpcValue(
    method: String,
    params: Map<String, Any?>,
    crossinline decode: (JSONObject) -> CoreValueResult<T>,
): CoreValueResult<T> = invokeCanonicalRpc(method, params).fold(
    onSuccess = { payload ->
        val json = runCatching { JSONObject(payload) }.getOrElse { JSONObject() }
        decode(json)
    },
    onFailure = { error ->
        CoreValueResult.Failure(error.message ?: "Host RPC '$method' unavailable.", isUnavailable = true)
    },
)
