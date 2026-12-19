import XCTest
@testable import GoatMobileiOSCore

@MainActor
final class S13aLiveBrowserFloatFeederTests: XCTestCase {
    private func waitFor(_ predicate: @MainActor () async -> Bool) async -> Bool {
        for _ in 0..<50_000 {
            if await predicate() { return true }
            await Task.yield()
        }
        return false
    }

    func testTabsFramesDisconnectReconnectAndRelease() async {
        let service = PreviewRemoteBrowserService(tabs: [.init(id: "a", owner: .agent), .init(id: "b", owner: .person)])
        let feeder = LiveBrowserFloatFeeder(service: service, threadId: "thread")
        feeder.start()
        let initial = await waitFor { feeder.model.cards.count == 2 && feeder.model.cards.allSatisfy { $0.frame != nil } }
        XCTAssertTrue(initial)
        await service.pushFrame(tabId: "a", seq: 100)
        let high = await waitFor { feeder.model.cards.first(where: { $0.tabId == "a" })?.frame?.seq == 100 }
        XCTAssertTrue(high)
        await service.setOffline(true)
        let disconnected = await waitFor { feeder.model.cards.first?.tabId == nil }
        XCTAssertTrue(disconnected)
        await service.setOffline(false)
        let reconnected = await waitFor { feeder.model.cards.count == 2 }
        XCTAssertTrue(reconnected)
        await service.pushFrame(tabId: "a", seq: 1)
        let reset = await waitFor { feeder.model.cards.first(where: { $0.tabId == "a" })?.frame?.seq == 1 }
        XCTAssertTrue(reset)
        await feeder.release(tabId: "a")
        let releases = await service.releaseCount()
        XCTAssertEqual(releases, 1)
        await service.hostClosedTab("b")
        let closed = await waitFor { feeder.model.cards.count == 1 }
        XCTAssertTrue(closed)
        feeder.stop()
    }

    func testPermissionAndVisibility() async {
        let service = PreviewRemoteBrowserService(liveAccess: .off)
        let feeder = LiveBrowserFloatFeeder(service: service, threadId: "thread", hasBrowserWork: true)
        feeder.start()
        let loaded = await waitFor { await service.capabilityCallCount() > 0 }
        XCTAssertTrue(loaded)
        XCTAssertTrue(feeder.model.cards.isEmpty)
        feeder.stop()
        let allowed = LiveBrowserFloatFeeder(service: PreviewRemoteBrowserService(), threadId: "thread", hasBrowserWork: true)
        allowed.start()
        let shown = await waitFor { !allowed.model.cards.isEmpty }
        XCTAssertTrue(shown)
        allowed.setFocused(false)
        XCTAssertTrue(allowed.model.cards.isEmpty)
        allowed.setFocused(true)
        allowed.setForeground(false)
        XCTAssertTrue(allowed.model.cards.isEmpty)
        allowed.stop()
    }
}
