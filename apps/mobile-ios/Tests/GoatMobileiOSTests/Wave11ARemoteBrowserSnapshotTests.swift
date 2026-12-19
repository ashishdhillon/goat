import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import XCTest
@testable import GoatMobileiOSCore

/// Opt-in headless ImageRenderer PNGs of the remote browser screen (Light and Dark at 2x, material fallback for the
/// floating chrome). Set GOAT_SNAPSHOT_DIR to write them; every CI and plain swift test run skips, and nothing is
/// written to the repository.
@MainActor
final class Wave11ARemoteBrowserSnapshotTests: XCTestCase {
    func testRenderLightAndDarkScreens() async throws {
        guard let path = ProcessInfo.processInfo.environment["GOAT_SNAPSHOT_DIR"], !path.isEmpty else {
            throw XCTSkip("Set GOAT_SNAPSHOT_DIR to write remote browser evidence PNGs")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cases: [(String, GoatColorPalette, ColorScheme, Bool)] = [
            ("remote-browser-light-controlling", .light, .light, true),
            ("remote-browser-dark-controlling", .dark, .dark, true),
            ("remote-browser-light-watching", .light, .light, false),
            ("remote-browser-dark-watching", .dark, .dark, false),
            ("remote-browser-light-curtain", .light, .light, false),
            ("remote-browser-dark-curtain", .dark, .dark, false),
        ]
        for (name, palette, scheme, controlling) in cases {
            let service = PreviewRemoteBrowserService()
            let viewModel = RemoteBrowserViewModel(service: service, threadId: "thr-remote-browser")
            await viewModel.load()
            for _ in 0..<100_000 {
                if viewModel.frame != nil { break }
                await Task.yield()
            }
            XCTAssertNotNil(viewModel.frame, "first frame for \(name)")
            if controlling { _ = await viewModel.takeControl() }
            if name.hasSuffix("curtain"), let tab = viewModel.activeTabId {
                await service.pushUnavailable(tabId: tab, reason: "private")
                for _ in 0..<100_000 {
                    if viewModel.unavailableReason != nil { break }
                    await Task.yield()
                }
                XCTAssertEqual(viewModel.unavailableReason, .privacyCurtain)
            }
            let view = RemoteBrowserScreenView(viewModel: viewModel, onClose: {}, managesLifecycle: false)
                .environment(\.goatPalette, palette)
                .environment(\.colorScheme, scheme)
                .environment(\.remoteBrowserHeadlessRender, true)
                .frame(width: 390, height: 844)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.cgImage, "render \(name)")
            let url = directory.appendingPathComponent("\(name).png")
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            XCTAssertEqual(image.width, 780)
            viewModel.teardown()
        }
    }
}
