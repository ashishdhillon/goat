import SwiftUI
import XCTest
@testable import GoatMobileiOSCore

/// Headless renders for PR evidence (TICKET-10, TICKET-11, TICKET-12); set THREAD_FEED_EVIDENCE_DIR to write PNGs.
@MainActor
final class ThreadFeedRestRenderTests: XCTestCase {
    private func write<V: View>(_ name: String, _ content: @escaping (GoatColorPalette) -> V) throws {
        for (palette, scheme, suffix) in [(GoatColorPalette.light, ColorScheme.light, "light"), (GoatColorPalette.dark, ColorScheme.dark, "dark")] {
            let view = content(palette)
                .padding(16)
                .frame(width: 393, alignment: .topLeading)
                // The feed's LazyVStack sizes each row at its ideal height.
                .fixedSize(horizontal: false, vertical: true)
                .background(ThreadRNFeedStyle.threadCanvas(for: palette).color)
                .environment(\.goatPalette, palette)
                .environment(\.colorScheme, scheme)
                .environment(\.threadFeedStaticRendering, true)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 3
            let image = try XCTUnwrap(renderer.cgImage, "\(name) \(suffix)")
            XCTAssertGreaterThan(image.height, 150)
            if let dir = ProcessInfo.processInfo.environment["THREAD_FEED_EVIDENCE_DIR"] {
                let url = URL(fileURLWithPath: dir).appendingPathComponent("headless-\(name)-\(suffix).png")
                let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
                CGImageDestinationAddImage(destination, image, nil)
                XCTAssertTrue(CGImageDestinationFinalize(destination))
            }
        }
    }

    func testPendingApprovalAndQuestionCards() async throws {
        let approvalVM = ThreadDetailViewModel(threadID: "thr-keychain", machineID: "mac-studio", client: PreviewGoatCoreClient())
        await approvalVM.load()
        let questionVM = ThreadDetailViewModel(threadID: "thr-ios-scaffold", client: PreviewGoatCoreClient())
        await questionVM.load()
        XCTAssertEqual(ThreadPendingRequests.approvals(in: approvalVM.messages).count, 1)
        XCTAssertEqual(ThreadPendingRequests.questions(in: questionVM.messages).count, 1)
        try write("pending-approval-and-question") { _ in
            VStack(spacing: 0) {
                ThreadPendingRequestsView(viewModel: approvalVM)
                ThreadPendingRequestsView(viewModel: questionVM)
            }
        }
    }

    func testRichFencesAndArtifactChip() throws {
        let tick = "\u{60}\u{60}\u{60}"
        let markdown = """
        Weekly build times:

        \(tick)chart-json
        {"type":"bar","title":"Build minutes","data":[{"label":"Mon","value":12},{"label":"Tue","value":9},{"label":"Wed","value":14}],"x":"label","y":"value"}
        \(tick)

        \(tick)mermaid
        graph TD
          A[Prompt] --> B[Work log]
          B --> C[Reply]
        \(tick)

        \(tick)html
        <b>stays code</b>
        \(tick)
        """
        try write("rich-fences-and-artifact-chip") { _ in
            VStack(alignment: .leading, spacing: 12) {
                ThreadMarkdownRendererView(markdown: markdown)
                TurnArtifactCardsStackView(
                    items: [GoatTurnArtifactItem(artifactId: "art_suspension_plan", title: "Suspension cutover plan")],
                    onOpen: { _ in }
                )
            }
        }
    }
}

