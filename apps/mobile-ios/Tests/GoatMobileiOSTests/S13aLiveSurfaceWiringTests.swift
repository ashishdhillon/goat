import Foundation
import SwiftUI
import XCTest
@testable import GoatMobileiOSCore

/// S13a wiring (pass-3 P3C-01, P3C-10): routes register only with a client, open as full-screen modal layers,
/// carry their launch focus to the presented layer, and the wide thread opens the inspector instead.
@MainActor
final class S13aLiveSurfaceWiringTests: XCTestCase {
    private let ref = GoatThreadRef(environmentId: "env-1", threadId: "thr-1")

    private func navigator() -> GoatNavigator {
        let navigator = GoatNavigator(registry: GoatDestinationRegistry())
        navigator.onUnregisteredRoute = { _ in }
        return navigator
    }

    func testRoutesRegisterOnlyForSuppliedClients() {
        let none = navigator()
        LiveSurfaceDestinations.register(into: none.registry, navigator: none, clients: LiveSurfaceClients())
        XCTAssertFalse(none.canOpen(.threadDevicePreview))
        XCTAssertFalse(none.canOpen(.threadBrowserPreview))
        XCTAssertFalse(LiveSurfaceActions(thread: ref, navigator: none).openDevicePreview(), "no client, no screen, no entry")
        XCTAssertTrue(none.presentations.isEmpty)

        let deviceOnly = navigator()
        LiveSurfaceDestinations.register(
            into: deviceOnly.registry, navigator: deviceOnly, clients: LiveSurfaceClients(device: PreviewDevicePreviewClient())
        )
        XCTAssertTrue(deviceOnly.canOpen(.threadDevicePreview))
        XCTAssertFalse(deviceOnly.canOpen(.threadBrowserPreview), "each surface is independent")
        XCTAssertFalse(LiveSurfaceClients.current.device == nil && LiveSurfaceClients.current.browser == nil
            && ProcessInfo.processInfo.arguments.contains("-goat-preview-demo"))
    }

    func testFloatingControlOpensFullScreenModalsWithLaunchFocus() throws {
        let nav = navigator()
        LiveSurfaceDestinations.register(
            into: nav.registry, navigator: nav,
            clients: LiveSurfaceClients(device: PreviewDevicePreviewClient(), browser: PreviewRemoteBrowserService())
        )
        let actions = LiveSurfaceActions(thread: ref, navigator: nav)
        XCTAssertTrue(actions.openDevicePreview())
        let layer = try XCTUnwrap(nav.presentations.last)
        XCTAssertEqual(layer.root, .threadDevicePreview(ref))
        XCTAssertEqual(layer.root.presentation, .fullScreenModal)
        let requests = LiveSurfaceDestinations.requests(for: nav)
        XCTAssertEqual(requests.take(for: layer.root, in: nav), .device(key: nil))
        XCTAssertNil(requests.take(for: layer.root, in: nav), "consumed once")

        nav.dismissPresentation()
        XCTAssertTrue(actions.maximizeDevice(deviceKey: #"["local","A1B2-SIM"]"#))
        let maximized = try XCTUnwrap(nav.presentations.last)
        XCTAssertEqual(requests.take(for: maximized.root, in: nav), .device(key: #"["local","A1B2-SIM"]"#),
                       "a new launch of the same route carries its own focus")

        XCTAssertTrue(actions.openBrowserPreview())
        let browser = try XCTUnwrap(nav.presentations.last)
        XCTAssertEqual(browser.root, .threadBrowserPreview(ref))
        XCTAssertEqual(requests.take(for: browser.root, in: nav), .browser(tabId: nil, surface: .browser))
    }

    func testDismissedLayerDropsItsUnusedFocus() {
        let nav = navigator()
        LiveSurfaceDestinations.register(
            into: nav.registry, navigator: nav, clients: LiveSurfaceClients(browser: PreviewRemoteBrowserService())
        )
        let actions = LiveSurfaceActions(thread: ref, navigator: nav)
        XCTAssertTrue(actions.openLiveView(sourceThreadId: nil, tabId: "tab-2"))
        let requests = LiveSurfaceDestinations.requests(for: nav)
        XCTAssertEqual(requests.pendingCount, 1)
        nav.dismissPresentation()
        XCTAssertNil(requests.take(for: .threadBrowserPreview(ref), in: nav))
        XCTAssertEqual(requests.pendingCount, 0)
    }

    func testRefusedNavigationRecordsNothing() {
        let nav = navigator()
        let actions = LiveSurfaceActions(thread: ref, navigator: nav)
        XCTAssertFalse(actions.openBrowserPreview())
        XCTAssertEqual(LiveSurfaceDestinations.requests(for: nav).pendingCount, 0)
    }

    func testWorkLogCellOpensItsSourceThread() throws {
        let nav = navigator()
        LiveSurfaceDestinations.register(
            into: nav.registry, navigator: nav, clients: LiveSurfaceClients(browser: PreviewRemoteBrowserService())
        )
        let actions = LiveSurfaceActions(thread: ref, navigator: nav)
        XCTAssertTrue(actions.openLiveView(sourceThreadId: "thr-child", tabId: "tab-7"))
        let layer = try XCTUnwrap(nav.presentations.last)
        let child = GoatThreadRef(environmentId: "env-1", threadId: "thr-child")
        XCTAssertEqual(layer.root, .threadBrowserPreview(child), "thread-work-log.tsx:1130-1138 uses the cell's sourceThreadId")
        XCTAssertEqual(LiveSurfaceDestinations.requests(for: nav).take(for: layer.root, in: nav), .browser(tabId: "tab-7", surface: .browser))

        nav.dismissPresentation()
        XCTAssertTrue(actions.openLiveView(sourceThreadId: "thr-child", tabId: "ignored", surface: .desktop))
        let desktop = try XCTUnwrap(nav.presentations.last)
        XCTAssertEqual(LiveSurfaceDestinations.requests(for: nav).take(for: desktop.root, in: nav), .browser(tabId: nil, surface: .desktop),
                       "a desktop or window cell opens the desktop surface, which has no tabs")
    }

    func testWideThreadOpensTheInspectorInsteadOfTheFullScreenRoute() {
        let nav = navigator()
        LiveSurfaceDestinations.register(
            into: nav.registry, navigator: nav, clients: LiveSurfaceClients(device: PreviewDevicePreviewClient())
        )
        var inspectorOpened = 0
        let actions = LiveSurfaceActions(
            thread: ref, navigator: nav, isWideLayout: { true }, openDeviceInspector: { inspectorOpened += 1 }
        )
        XCTAssertTrue(actions.openDevicePreview())
        XCTAssertEqual(inspectorOpened, 1)
        XCTAssertTrue(nav.presentations.isEmpty, "ThreadDetailScreen.tsx:333-345: wide threads embed it")
    }

    func testRegisteredBuildersDrawTheRouteScreens() {
        let nav = navigator()
        LiveSurfaceDestinations.register(
            into: nav.registry, navigator: nav,
            clients: LiveSurfaceClients(device: PreviewDevicePreviewClient(), browser: PreviewRemoteBrowserService())
        )
        XCTAssertNotNil(nav.registry.view(for: .threadDevicePreview(ref)))
        XCTAssertNotNil(nav.registry.view(for: .threadBrowserPreview(ref)))
        XCTAssertTrue(LiveSurfaceThreadIds.isRemoteMachineThread("goat2-remote:abc"))
        XCTAssertFalse(LiveSurfaceThreadIds.isRemoteMachineThread("thr-1"))
    }

    func testDemoDeviceClientFollowsTheThreadAndStreams() async {
        let client = PreviewDevicePreviewClient(followsRequestedThread: true, demoStreams: true)
        let snapshot = try? await client.loadSnapshot(threadId: "thr-anything")
        XCTAssertEqual(Set(snapshot?.sessions.map(\.threadId) ?? []), ["thr-anything"])
        let timer = ManualTimer()
        let model = DevicePreviewViewModel(threadId: "thr-anything", client: client, sleeper: { _ in try await timer.park() })
        await model.load()
        for _ in 0..<20_000 where model.displayedImage == nil || !model.inputConnected { await Task.yield() }
        XCTAssertNotNil(model.displayedImage)
        XCTAssertTrue(model.inputConnected)
        model.stop()
    }
}
