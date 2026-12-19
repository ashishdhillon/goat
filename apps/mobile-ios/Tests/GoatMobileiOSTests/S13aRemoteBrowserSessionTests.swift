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
}
