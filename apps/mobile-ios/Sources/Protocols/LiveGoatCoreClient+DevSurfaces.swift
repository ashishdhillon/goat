import Foundation

// MARK: - LiveGoatCoreClient M4-A Developer Surface RPCs

public extension LiveGoatCoreClient {
    func loadDiffSnapshot(threadID: String?, scope: DiffScope) async throws -> DiffSnapshot {
        _ = try await performCanonicalRPC(
            method: "diff.snapshot",
            params: ["threadId": threadID ?? "", "scope": scope.rawValue]
        )
        throw GoatCoreError.rpcFailure(message: "Diff snapshot requires an active host response.")
    }

    func loadDiffFile(threadID: String?, scope: DiffScope, path: String) async throws -> DiffFileDetail {
        _ = try await performCanonicalRPC(
            method: "diff.file",
            params: ["threadId": threadID ?? "", "scope": scope.rawValue, "path": path]
        )
        throw GoatCoreError.rpcFailure(message: "Diff file requires an active host response.")
    }

    func toggleDiffFileReviewed(threadID: String?, scope: DiffScope, path: String) async throws -> Bool {
        _ = try await performCanonicalRPC(
            method: "diff.toggleReviewed",
            params: ["threadId": threadID ?? "", "scope": scope.rawValue, "path": path]
        )
        return true
    }

    func loadDiffReviewComments(threadID: String?, path: String) async throws -> [PrReviewCommentItem] {
        _ = try await performCanonicalRPC(
            method: "diff.comments",
            params: ["threadId": threadID ?? "", "path": path]
        )
        return []
    }

    func loadFilesSnapshot(threadID: String?, dirPath: String) async throws -> FilesSnapshot {
        _ = try await performCanonicalRPC(
            method: "files.list",
            params: ["threadId": threadID ?? "", "path": dirPath]
        )
        throw GoatCoreError.rpcFailure(message: "Files snapshot requires an active host response.")
    }

    func setDirectoryExpanded(threadID: String?, dirPath: String, expanded: Bool) async throws -> FilesSnapshot {
        try await loadFilesSnapshot(threadID: threadID, dirPath: dirPath)
    }

    func loadFilePreview(
        threadID: String?,
        path: String,
        startLine: Int,
        endLine: Int
    ) async throws -> FilePreviewResult {
        _ = try await performCanonicalRPC(
            method: "files.preview",
            params: ["threadId": threadID ?? "", "path": path, "startLine": startLine, "endLine": endLine]
        )
        throw GoatCoreError.rpcFailure(message: "File preview requires an active host response.")
    }

    func searchFiles(threadID: String?, query: String, limit: Int) async throws -> [FileSearchMatchItem] {
        _ = try await performCanonicalRPC(
            method: "files.search",
            params: ["threadId": threadID ?? "", "query": query, "limit": limit]
        )
        return []
    }

    func invalidateFilePath(threadID: String?, path: String) async throws -> FilesSnapshot {
        try await loadFilesSnapshot(threadID: threadID, dirPath: path)
    }

    func loadTerminalSnapshot(threadID: String?) async throws -> TerminalSnapshot {
        _ = try await performCanonicalRPC(method: "terminal.list", params: ["threadId": threadID ?? ""])
        throw GoatCoreError.rpcFailure(message: "Terminal snapshot requires an active host response.")
    }

    func selectTerminalSession(sessionID: String) async throws -> TerminalSnapshot {
        _ = try await performCanonicalRPC(method: "terminal.select", params: ["sessionId": sessionID])
        throw GoatCoreError.rpcFailure(message: "Terminal session requires an active host response.")
    }

    func createTerminalSession(threadID: String?, cwd: String?, title: String?) async throws -> TerminalSessionItem {
        _ = try await performCanonicalRPC(
            method: "terminal.create",
            params: ["threadId": threadID ?? "", "cwd": cwd ?? "", "title": title ?? ""]
        )
        throw GoatCoreError.rpcFailure(message: "Terminal session creation requires an active host response.")
    }

    func sendTerminalInput(sessionID: String, input: String) async throws -> TerminalSessionItem {
        _ = try await performCanonicalRPC(
            method: "terminal.input",
            params: ["sessionId": sessionID, "input": input]
        )
        throw GoatCoreError.rpcFailure(message: "Terminal input requires an active host response.")
    }

    func clearTerminalScrollback(sessionID: String) async throws -> TerminalSessionItem {
        _ = try await performCanonicalRPC(method: "terminal.clear", params: ["sessionId": sessionID])
        throw GoatCoreError.rpcFailure(message: "Terminal scrollback clear requires an active host response.")
    }

    func reconnectTerminalSession(sessionID: String) async throws -> TerminalSessionItem {
        _ = try await performCanonicalRPC(method: "terminal.reconnect", params: ["sessionId": sessionID])
        throw GoatCoreError.rpcFailure(message: "Terminal reconnect requires an active host response.")
    }

    func closeTerminalSession(sessionID: String) async throws -> TerminalSnapshot {
        _ = try await performCanonicalRPC(method: "terminal.close", params: ["sessionId": sessionID])
        throw GoatCoreError.rpcFailure(message: "Terminal close requires an active host response.")
    }

    func loadPullRequests(filter: PrFilter) async throws -> PrSnapshot {
        var params: [String: Any] = ["watchedOnly": filter.watchedOnly]
        if let state = filter.state { params["state"] = state.rawValue }
        if let repo = filter.repo { params["repo"] = repo }
        if let query = filter.searchQuery { params["searchQuery"] = query }
        _ = try await performCanonicalRPC(method: "pull_request.list", params: params)
        throw GoatCoreError.rpcFailure(message: "Pull request list requires an active host response.")
    }

    func loadPullRequestDetail(prID: String) async throws -> PrDetailItem {
        _ = try await performCanonicalRPC(method: "pull_request.read", params: ["prId": prID])
        throw GoatCoreError.rpcFailure(message: "Pull request detail requires an active host response.")
    }

    func setPullRequestWatched(prID: String, watched: Bool) async throws -> PrSummaryItem {
        _ = try await performCanonicalRPC(
            method: watched ? "pull_request.watch" : "pull_request.unwatch",
            params: ["prId": prID]
        )
        throw GoatCoreError.rpcFailure(message: "Pull request watch update requires an active host response.")
    }

    func performPullRequestAction(prID: String, action: PrActionKind) async throws -> PrDetailItem {
        var params: [String: Any] = ["prId": prID]
        switch action {
        case let .merge(method, expectedHeadSHA):
            params["action"] = "merge"
            params["method"] = method.rawValue
            params["expectedHeadSha"] = expectedHeadSHA
        case let .approve(expectedHeadSHA):
            params["action"] = "approve"
            params["expectedHeadSha"] = expectedHeadSHA
        case let .requestChanges(body, expectedHeadSHA):
            params["action"] = "request_changes"
            params["body"] = body
            params["expectedHeadSha"] = expectedHeadSHA
        case let .close(expectedHeadSHA):
            params["action"] = "close"
            params["expectedHeadSha"] = expectedHeadSHA
        case let .reopen(expectedHeadSHA):
            params["action"] = "reopen"
            params["expectedHeadSha"] = expectedHeadSHA
        }
        _ = try await performCanonicalRPC(
            method: "pull_request.action",
            params: params
        )
        throw GoatCoreError.rpcFailure(message: "Pull request action requires an active host response.")
    }
}
