import XCTest
@testable import GoatMobileiOSCore

final class TerminalViewModelTests: XCTestCase {
    @MainActor
    func testTerminalWritesReconnectsClearsAndCloses() async {
        let client = PreviewGoatCoreClient()
        let vm = TerminalViewModel(threadID: "thr-ios-scaffold", client: client)
        await vm.loadRoute()
        XCTAssertEqual(vm.activeSession?.sessionID, "term-build-1")
        _ = await vm.writeTerminal("pwd")
        XCTAssertTrue(vm.activeSession?.outputLines.contains(where: { $0.text == "/Users/jun/Developer/goat" }) ?? false)
        _ = await vm.writeTerminal("\u{03}")
        XCTAssertEqual(vm.activeSession?.outputLines.last?.text, "^C")
        await vm.openSession("term-relay-2")
        XCTAssertTrue(vm.showsDisconnectedBanner)
        await vm.reconnectActiveSession()
        XCTAssertEqual(vm.activeSession?.status, .running)
        XCTAssertEqual(vm.activeSession?.reconnectGeneration, 3)
        await vm.clearScrollback()
        XCTAssertEqual(vm.activeSession?.outputLines.count, 0)
        await vm.closeTerminal()
        XCTAssertFalse(vm.sessions.contains(where: { $0.sessionID == "term-relay-2" }))
    }
}
