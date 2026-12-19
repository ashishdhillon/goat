import SwiftUI
import XCTest
@testable import GoatMobileiOSCore

/// P5B1-04/05/06: images and video open the media viewer, never the file screen; the viewer keeps the gallery and RN's
/// media actions (RN useThreadFeedMarkdown.tsx:196-206, MediaImagePreview.tsx, state/mediaActions.ts:168-236).
@MainActor
final class ThreadMediaViewerTests: XCTestCase {
    private let images = [
        ThreadMarkdownImage(alt: "chart", source: "https://example.com/chart.png"),
        ThreadMarkdownImage(alt: "shot", source: "docs/shot.png"),
        ThreadMarkdownImage(alt: "clip", source: "docs/demo.mp4"),
    ]

    func testAWorkspaceImageOpensTheViewerOnlyWhenTheClientCanLoadIt() {
        let withLoader = ThreadMediaItem.gallery(images, canLoadWorkspace: true)
        XCTAssertEqual(withLoader.map(\.source), [.web(URL(string: "https://example.com/chart.png")!), .workspace(path: "docs/shot.png"), .workspace(path: "docs/demo.mp4")])
        XCTAssertEqual(withLoader.map(\.kind), [.image, .image, .video])
        let without = ThreadMediaItem.gallery(images, canLoadWorkspace: false)
        XCTAssertEqual(without.map(\.id), [0], "without a loader the workspace images draw their alt text, with no tap")
    }

    func testAMediaFileLinkNeverUsesTheFileScreen() {
        func linked(_ href: String, file: Bool, media: Bool) -> Bool {
            let spans = InlineMarkdownParser.parse("see [it](\(href))")
            let text = ThreadInlineMarkdownRenderer.attributedString(from: spans, palette: .light, canOpenFeedFile: file, canOpenFeedMedia: media)
            return text.runs.contains { $0.link != nil }
        }
        XCTAssertFalse(linked("docs/shot.png", file: true, media: false), "a registered file screen does not take an image")
        XCTAssertTrue(linked("docs/shot.png", file: false, media: true))
        XCTAssertTrue(linked("docs/notes.md", file: true, media: false))
        XCTAssertFalse(linked("docs/notes.md", file: false, media: true))
    }

    func testTheViewerOffersRNsMediaActions() {
        let web = ThreadMediaItem(id: 0, title: "", source: .web(URL(string: "https://example.com/a.png")!), kind: .image)
        let workspaceVideo = ThreadMediaItem(id: 1, title: "", source: .workspace(path: "docs/a.mp4"), kind: .video)
        XCTAssertEqual(web.actionTitles, ["Copy URL", "Copy image", "Save or share"])
        XCTAssertEqual(workspaceVideo.actionTitles, ["Copy relative path", "Save or share"])
    }

    func testOnlyAClientThatServesMediaGetsALoader() async throws {
        XCTAssertNil(ThreadFeedNavigation.workspaceMediaLoader(client: UnconfiguredGoatCoreClient(), threadID: "t"))
        let load = try XCTUnwrap(ThreadFeedNavigation.workspaceMediaLoader(client: PreviewGoatCoreClient(), threadID: "thr-ios-scaffold"))
        let url = try await load("docs/shot.png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testMediaKindsFollowTheExtension() {
        XCTAssertEqual(ThreadMediaKind(path: "a/b.PNG"), .image)
        XCTAssertEqual(ThreadMediaKind(path: "clip.mov?t=2"), .video)
        XCTAssertEqual(ThreadMediaKind(path: "notes.md"), .file)
    }
}
