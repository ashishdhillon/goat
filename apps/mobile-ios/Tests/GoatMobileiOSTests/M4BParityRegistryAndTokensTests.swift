import Foundation
import XCTest
@testable import GoatMobileiOSCore

final class M4BParityRegistryAndTokensTests: XCTestCase {
    func testRouteRegistryExposesRemainingDisjointParitySurface() {
        XCTAssertEqual(M4BRouteRegistry.allRoutes, [.mediaStudio])
        XCTAssertEqual(M4BRouteRegistry.descriptors.count, 1)
        XCTAssertEqual(M4BRouteRegistry.descriptors.map(\.routePath), ["m4b/media-studio"])
        XCTAssertEqual(M4BRouteRegistry.descriptors.map(\.domainKey), ["media_studio"])

        // Deleted invented/dropped surfaces and M4-A routes must not resolve.
        for excludedPath in [
            "m4b/git-write",
            "m4b/notes",
            "m4b/memory",
            "m4b/live-view",
            "m4a/diff-viewer",
            "m4a/files",
            "m4a/terminal",
            "m4a/pull-requests",
            "diff",
            "files",
        ] {
            XCTAssertNil(M4BRouteRegistry.resolve(path: excludedPath))
            XCTAssertFalse(M4BRouteRegistry.handles(path: excludedPath))
        }
    }

    func testRouteResolutionNormalizesSlashesCaseAndDomainKeys() {
        XCTAssertEqual(M4BRouteRegistry.resolve(path: "m4b/media-studio"), .mediaStudio)
        XCTAssertNil(M4BRouteRegistry.resolve(path: "/m4b/live-view"))
        XCTAssertNil(M4BRouteRegistry.resolve(path: "/m4b/git-write/"))
        XCTAssertNil(M4BRouteRegistry.resolve(path: "  M4B/NOTES  "))
        XCTAssertNil(M4BRouteRegistry.resolve(path: "m4b/memory"))

        XCTAssertEqual(M4BRouteRegistry.resolve(domainKey: "media_studio"), .mediaStudio)
        XCTAssertNil(M4BRouteRegistry.resolve(domainKey: "live_view"))
        XCTAssertNil(M4BRouteRegistry.resolve(domainKey: "git_write"))
        XCTAssertNil(M4BRouteRegistry.resolve(domainKey: "NOTES"))
        XCTAssertNil(M4BRouteRegistry.resolve(domainKey: "memory"))
        XCTAssertNil(M4BRouteRegistry.resolve(domainKey: "terminal"))
    }

    func testSafetyGateMetadata() {
        XCTAssertFalse(M4BRouteRegistry.descriptor(for: .mediaStudio).hasSafetyGate)
    }

    @MainActor
    func testPreviewClientsFactoryAndScreenFactoryConstructRemainingSurface() async throws {
        let clients = M4BParityClients.preview()

        let mediaSnapshot = try await clients.mediaStudio.loadSnapshot(filter: MediaGalleryFilter())
        XCTAssertFalse(mediaSnapshot.assets.isEmpty)

        for route in M4BRouteRegistry.allRoutes {
            let view = M4BScreenFactory.makeView(for: route, clients: clients, onBack: {})
            XCTAssertNotNil(view)
        }

        let fallbackView = M4BScreenFactory.makeView(path: "unknown/route", clients: clients, onBack: {})
        XCTAssertNotNil(fallbackView)
    }

    func testVisualTokenInvariantsMatchDesignSystemSSOT() {
        // Light palette invariants
        XCTAssertEqual(GoatColorPalette.light.screen.hexString, "#F1F2F4")
        XCTAssertEqual(GoatColorPalette.light.card.hexString, "#FDFDFE")
        XCTAssertEqual(GoatColorPalette.light.foreground.hexString, "#15171B")
        XCTAssertEqual(GoatColorPalette.light.primary.hexString, "#15171B")

        // Dark palette invariants (no pure #000000 canvas)
        XCTAssertNotEqual(GoatColorPalette.dark.screen.hexString, "#000000")
        XCTAssertEqual(GoatColorPalette.dark.screen.hexString, "#0B0B0D")
        XCTAssertEqual(GoatColorPalette.dark.foreground.hexString, "#F1F2F5")

        // WCAG AA contrast >= 4.5:1 on both palettes for primary foreground ink
        XCTAssertGreaterThanOrEqual(
            GoatColorPalette.light.foreground.contrastRatio(against: GoatColorPalette.light.screen),
            4.5
        )
        XCTAssertGreaterThanOrEqual(
            GoatColorPalette.dark.foreground.contrastRatio(against: GoatColorPalette.dark.screen),
            4.5
        )

        // Touch target floor >= 44pt
        XCTAssertGreaterThanOrEqual(GoatTokens.Layout.minTouchTarget, 44)
    }
}
