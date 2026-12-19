import XCTest
@testable import GoatMobileiOSCore

private actor RetrySleepProbe {
    private var calls = 0
    func record() { calls += 1 }
    func count() -> Int { calls }
}

@MainActor
final class S13aRemoteBrowserSessionTests: XCTestCase {
    func testFailedLoadDoesNotScheduleTimerRetry() async {
        let service = PreviewRemoteBrowserService()
        await service.setOffline(true)
        let probe = RetrySleepProbe()
        let model = RemoteBrowserViewModel(service: service, threadId: "thread", sleep: { _ in
            await probe.record()
        })
        await model.load()
        for _ in 0..<100 { await Task.yield() }
        let count = await probe.count()
        XCTAssertEqual(count, 0, "failed loads must wait for a session change, not a timer")
        model.teardown()
    }

    func testDisconnectDropsFrameAndOnlyNewGenerationReloads() async {
        let service = PreviewRemoteBrowserService()
        let model = RemoteBrowserViewModel(service: service, threadId: "thread")
        await model.load()
        for _ in 0..<10_000 {
            if model.frame != nil { break }
            await Task.yield()
        }
        XCTAssertNotNil(model.frame)
        await service.setOffline(true)
        for _ in 0..<10_000 {
            if model.unavailableReason == .disconnected { break }
            await Task.yield()
        }
        XCTAssertEqual(model.unavailableReason, .disconnected)
        XCTAssertNil(model.frame)
        await service.setOffline(false)
        for _ in 0..<10_000 {
            if model.frame != nil { break }
            await Task.yield()
        }
        XCTAssertNotNil(model.frame)
        let reconnectedCalls = await service.capabilityCallCount()
        XCTAssertEqual(reconnectedCalls, 2)
        await service.pushSessionState(.connected(generation: 1))
        for _ in 0..<100 { await Task.yield() }
        let duplicateCalls = await service.capabilityCallCount()
        XCTAssertEqual(duplicateCalls, 2)
        model.teardown()
        await service.pushSessionState(.connected(generation: 2))
        for _ in 0..<100 { await Task.yield() }
        let afterTeardown = await service.capabilityCallCount()
        XCTAssertEqual(afterTeardown, 2)
    }
}
