import SwiftUI
import XCTest
@testable import GoatMobileiOSCore

/// TICKET-12 / U3-30: a title-only chip under a settled turn's last reply (RN `TurnArtifactChip.tsx:10-24`,
/// `renderMessageEntry.tsx:691`).
@MainActor
final class ThreadTurnArtifactChipTests: XCTestCase {
    private func height(showsMeta: Bool, artifacts: [ThreadFeedArtifactRef], canOpenViewer: Bool = true) throws -> Int {
        let model = ThreadDetailViewModel(threadID: "thr-ios-scaffold", client: PreviewGoatCoreClient())
        let message = ThreadFeedMessage(
            item: ThreadMessageItem(id: "m", role: .assistant, authorLabel: "GOAT", body: "Saved the plan.", timestampLabel: "9:41", isStreaming: false),
            runID: "r1",
            createdAt: Date(timeIntervalSince1970: 0),
            artifacts: artifacts
        )
        let row = ThreadFeedRow.message(ThreadFeedMessageRow(message: message, showsAssistantMeta: showsMeta, checkpoint: nil))
        let view = ThreadFeedRowView(
            row: row, viewModel: model, disclose: { $0() }, onOpenThread: { _ in }, onOpenTurnDiff: { _ in },
            onOpenArtifact: canOpenViewer ? { _ in } : nil
        )
            .frame(width: 390)
            .environment(\.goatPalette, .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        return try XCTUnwrap(renderer.cgImage).height
    }

    func testChipMountsOnlyUnderTheSettledTurnsLastReply() throws {
        let refs = [ThreadFeedArtifactRef(id: "a1", artifactID: "art_1", title: "Cutover plan")]
        let bare = try height(showsMeta: true, artifacts: [])
        let withChip = try height(showsMeta: true, artifacts: refs)
        XCTAssertGreaterThanOrEqual(withChip - bare, 44, "one 44pt chip below the reply")
        XCTAssertEqual(try height(showsMeta: false, artifacts: refs), try height(showsMeta: false, artifacts: []))
    }

    func testNoChipWithoutAnArtifactViewer() throws {
        let refs = [ThreadFeedArtifactRef(id: "a1", artifactID: "art_1", title: "Cutover plan")]
        XCTAssertEqual(
            try height(showsMeta: true, artifacts: refs, canOpenViewer: false),
            try height(showsMeta: true, artifacts: []),
            "an entry point with no registered screen stays hidden (GoatAppDestinations)"
        )
    }

    func testPendingArtifactWithoutIDShowsNoChip() throws {
        let pending = [ThreadFeedArtifactRef(id: "a1", artifactID: nil, title: "Pending", pendingSourceItemID: "item-1")]
        XCTAssertEqual(try height(showsMeta: true, artifacts: pending) - (try height(showsMeta: true, artifacts: [])), 8,
                       "an unresolved chip draws nothing; only the stack's 8pt top margin remains")
    }
}

