import SwiftUI
import XCTest
@testable import GoatMobileiOSCore

private struct PendingTestAuthorizer: BiometricApprovalAuthorizer {
    let outcome: BiometricAuthorizationOutcome
    func authorizeApproval(reason: String) async -> BiometricAuthorizationOutcome { outcome }
}

/// TICKET-10 / U3-17 / U3-18: pending approvals and questions sit above the composer, not inside a message.
final class ThreadPendingRequestsTests: XCTestCase {
    private func message(approval: ThreadInlineApprovalCard? = nil, ask: ThreadAskRequestCard? = nil) -> ThreadMessageItem {
        ThreadMessageItem(id: "m", role: .assistant, authorLabel: "GOAT", body: "Needs a decision.", timestampLabel: "9:41", isStreaming: false, inlineApproval: approval, askRequest: ask)
    }

    func testApprovalChoicesFollowRNForEachKindOfRequest() {
        func labels(_ title: String, _ summary: String = "", id: String = "a1", options: [ThreadApprovalOption] = []) -> [String] {
            let approval = ThreadInlineApprovalCard(decisionID: id, title: title, summary: summary, requiresBiometricApproval: false, options: options)
            let resolved = ThreadApprovalPresentation.resolve(approval)
            return (approval.options.isEmpty ? resolved.fallbackOptions : approval.options).map(\.label)
        }
        XCTAssertEqual(labels("Run a command", "swift test"), ["Allow once", "Allow session", "Decline"])
        XCTAssertEqual(labels("Run a code cell", "Approve this exact single call only."), ["Allow once", "Decline"])
        XCTAssertEqual(labels("Sign in"), ["Continue", "Cancel"])
        XCTAssertEqual(labels("Computer use: Safari", id: "cua_1"), ["Allow once", "Decline"])
        XCTAssertEqual(labels("Computer use paused"), ["Resume", "Keep paused"])
        XCTAssertEqual(labels("Anything", options: [ThreadApprovalOption(decision: .accept, label: "Yes")]), ["Yes"])
        XCTAssertEqual(ThreadApprovalPresentation.resolve(
            ThreadInlineApprovalCard(decisionID: "cua_2", title: "Computer use: Safari", summary: "", requiresBiometricApproval: false)
        ).title, "Safari")
        XCTAssertEqual(ThreadApprovalDecision.cancel.action, .deny)
        XCTAssertEqual(ThreadApprovalDecision.acceptForSession.action, .approveForSession)
    }

    func testOnlyOpenRequestsArePending() {
        let open = ThreadInlineApprovalCard(decisionID: "a1", title: "Run a command", summary: "swift test", requiresBiometricApproval: false)
        let closed = ThreadInlineApprovalCard(decisionID: "a2", title: "Run", summary: "", requiresBiometricApproval: false, resolutionLabel: "Approved")
        let asked = ThreadAskRequestCard(decisionID: "q1", question: "Pick one", options: ["A", "B"])
        let answered = ThreadAskRequestCard(decisionID: "q2", question: "Pick", options: ["A"], answeredText: "A")
        let messages = [message(approval: open), message(approval: closed), message(ask: asked), message(ask: answered)]
        XCTAssertEqual(ThreadPendingRequests.approvals(in: messages).map(\.decisionID), ["a1"])
        XCTAssertEqual(ThreadPendingRequests.questions(in: messages).map(\.decisionID), ["q1"])
    }

    @MainActor
    func testMessageNoLongerDrawsApprovalOrQuestionCards() throws {
        func height(_ item: ThreadMessageItem) throws -> Int {
            let view = ThreadMessageCardView(message: item, streamingTail: nil, askDraftText: .constant(""), onResolveApproval: { _, _ in }, onAnswerAsk: { _, _ in })
                .frame(width: 390)
                .environment(\.goatPalette, .light)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            return try XCTUnwrap(renderer.cgImage).height
        }
        let withRequests = message(
            approval: ThreadInlineApprovalCard(decisionID: "a1", title: "Run a command", summary: "swift test", requiresBiometricApproval: false),
            ask: ThreadAskRequestCard(decisionID: "q1", question: "Pick one", options: ["A", "B"])
        )
        XCTAssertEqual(try height(withRequests), try height(message()))
    }

    @MainActor
    func testAllowSessionNeedsBiometricsAndResolvesTheApproval() async {
        let denied = ThreadDetailViewModel(
            threadID: "thr-keychain", machineID: "mac-studio", client: PreviewGoatCoreClient(),
            biometricAuthorizer: PendingTestAuthorizer(outcome: .denied("Biometric check failed"))
        )
        await denied.load()
        await denied.resolveInlineApproval(decisionID: "dec-1", action: .approveForSession)
        XCTAssertNil(denied.messages.first?.inlineApproval?.resolutionLabel, "Allow session must pass the same biometric gate as Allow once")

        let authorized = ThreadDetailViewModel(
            threadID: "thr-keychain", machineID: "mac-studio", client: PreviewGoatCoreClient(),
            biometricAuthorizer: PendingTestAuthorizer(outcome: .authorized)
        )
        await authorized.load()
        await authorized.resolveInlineApproval(decisionID: "dec-1", action: .approveForSession)
        XCTAssertEqual(authorized.messages.first?.inlineApproval?.resolutionLabel, "Approved")
        XCTAssertTrue(ThreadPendingRequests.approvals(in: authorized.messages).isEmpty)
    }

    @MainActor
    func testInboxAllowSessionTakesTheBiometricGate() async throws {
        let client = PreviewGoatCoreClient()
        let snapshot = try await client.loadWorkspaceSnapshot()
        let item = try XCTUnwrap(snapshot.inboxItems.first { $0.requiresBiometricApproval })
        let inbox = InboxViewModel()
        let resolved = await inbox.resolve(
            item: item,
            action: .approveForSession,
            using: client,
            authorizer: PendingTestAuthorizer(outcome: .denied("Biometric check failed"))
        )
        XCTAssertFalse(resolved, "a denied biometric check must stop Allow session")
        let after = try await client.loadWorkspaceSnapshot()
        XCTAssertTrue(after.inboxItems.contains { $0.id == item.id })
    }

    func testFeedMergeKeepsTheTurnsArtifacts() {
        let artifacts = [ThreadFeedArtifactRef(id: "a1", artifactID: "art_1", title: "Plan")]
        let streaming = ThreadMessageItem(id: "m", role: .assistant, authorLabel: "GOAT", body: "Saved.", timestampLabel: "9:41", isStreaming: true)
        let committed = ThreadMessageItem(id: "m", role: .assistant, authorLabel: "GOAT", body: "Saved.", timestampLabel: "9:41", isStreaming: false)
        let feed = ThreadFeedSource(entries: [.message(ThreadFeedMessage(item: streaming, runID: "r1", createdAt: Date(), artifacts: artifacts))])
        guard case .message(let merged) = ThreadFeedSourceResolver.merge(feed, messages: [committed]).entries.first else {
            return XCTFail("message missing")
        }
        XCTAssertEqual(merged.artifacts, artifacts)
    }
}

