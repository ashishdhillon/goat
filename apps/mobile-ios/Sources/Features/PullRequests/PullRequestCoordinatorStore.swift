import Foundation
import Observation

/// Per-PR pending review & comment draft state (RN `usePullRequestReviewDraft`, `pullRequestReviewDrafts.ts`).
public struct PullRequestReviewDraftState: Sendable, Equatable {
    public var summary: String
    public var comment: String
    public var comments: [PendingReviewComment]
    public var replacingDraftID: String?

    public init(
        summary: String = "",
        comment: String = "",
        comments: [PendingReviewComment] = [],
        replacingDraftID: String? = nil
    ) {
        self.summary = summary
        self.comment = comment
        self.comments = comments
        self.replacingDraftID = replacingDraftID
    }

    public var pendingReviewDraft: PendingReviewDraft {
        get { PendingReviewDraft(summary: summary, comments: comments) }
        set {
            summary = newValue.summary
            comments = newValue.comments
        }
    }
}

/// Shared coordinator state across all 13 Pull Request routes in one workspace session.
/// Keeps pending drafts, file jump requests, filter search selections and refresh signals in sync
/// across pushed routes and presented form sheets without mutating other lanes' files.
@Observable
@MainActor
public final class PullRequestCoordinatorStore {
    public let client: any GoatCoreClientProtocol
    public let preferences: PullRequestPreferencesStore

    public private(set) var draftsByKey: [String: PullRequestReviewDraftState] = [:]
    public private(set) var fileJumpByKey: [String: (path: String, token: String)] = [:]
    public private(set) var refreshNonceByKey: [String: Int] = [:]
    public private(set) var listRefreshNonce: Int = 0

    public init(
        client: any GoatCoreClientProtocol,
        preferences: PullRequestPreferencesStore = PullRequestPreferencesStore()
    ) {
        self.client = client
        self.preferences = preferences
    }

    public func draft(for target: GoatPullRequestTarget) -> PullRequestReviewDraftState {
        draftsByKey[target.storageKey] ?? PullRequestReviewDraftState()
    }

    public func updateDraft(for target: GoatPullRequestTarget, _ mutate: (inout PullRequestReviewDraftState) -> Void) {
        var next = draftsByKey[target.storageKey] ?? PullRequestReviewDraftState()
        mutate(&next)
        draftsByKey[target.storageKey] = next
    }

    public func requestFileJump(for target: GoatPullRequestTarget, path: String, token: String = UUID().uuidString) {
        fileJumpByKey[target.storageKey] = (path: path, token: token)
    }

    public func bumpRefresh(for target: GoatPullRequestTarget) {
        refreshNonceByKey[target.storageKey, default: 0] += 1
        listRefreshNonce += 1
    }

    public func bumpListRefresh() {
        listRefreshNonce += 1
    }

    public func refreshNonce(for target: GoatPullRequestTarget) -> Int {
        refreshNonceByKey[target.storageKey] ?? 0
    }
}

/// Bridges `GoatCoreClientProtocol` to Wave 12E's `PRInlineReviewService` for a specific `GoatPullRequestTarget`.
public struct GoatCorePRInlineReviewService: PRInlineReviewService {
    public let client: any GoatCoreClientProtocol
    public let target: GoatPullRequestTarget
    public let commit: String?

    public init(client: any GoatCoreClientProtocol, target: GoatPullRequestTarget, commit: String? = nil) {
        self.client = client
        self.target = target
        self.commit = commit
    }

    public func loadReviewContext(prID: String) async throws -> PRInlineReviewContext {
        async let detailTask = client.loadPullRequestDetailV2(target: target)
        async let diffTask = client.loadPullRequestDiff(target: target, commit: commit, cursor: nil)
        async let activityTask = client.loadPullRequestActivity(target: target)

        let detail = try await detailTask
        let diff = try await diffTask
        let activity = (try? await activityTask) ?? PullRequestActivityRecord()

        return PRInlineReviewContext(
            prID: prID,
            number: target.number,
            repository: target.repository,
            title: detail.entry.title,
            headSHA: diff.headSha.isEmpty ? detail.entry.headSha : diff.headSha,
            files: diff.files,
            threads: activity.discussions.map(\.thread),
            permissions: detail.capabilities.reviewPermissions
        )
    }

    public func submitReview(prID: String, submission: PRReviewSubmission) async throws {
        try await client.submitPullRequestReview(target: target, submission: submission)
    }

    public func replyToThread(prID: String, threadID: String, body: String) async throws -> ReviewThreadComment {
        try await client.replyToPullRequestThread(target: target, threadID: threadID, body: body)
    }

    public func setThreadResolved(prID: String, threadID: String, resolved: Bool) async throws -> ReviewThread {
        try await client.setPullRequestThreadResolution(target: target, threadID: threadID, resolved: resolved)
    }
}
