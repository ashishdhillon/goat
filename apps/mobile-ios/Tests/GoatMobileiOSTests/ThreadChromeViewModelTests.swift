import XCTest
@testable import GoatMobileiOSCore

/// The chrome view model: host load, Find and Board the screen runs itself, and destination routing.
@MainActor
final class ThreadChromeViewModelTests: XCTestCase {
    func testUnboundClientKeepsTheLoadingHeaderAndRecordsTheError() async {
        let chrome = ThreadChromeViewModel(threadID: "t1", client: UnconfiguredGoatCoreClient())
        await chrome.load()
        XCTAssertEqual(chrome.snapshot, .unloaded(threadID: "t1"))
        XCTAssertNotNil(chrome.lastLoadError)
    }

    func testPreviewClientLoadsHeaderData() async {
        let chrome = ThreadChromeViewModel(threadID: "t1", client: PreviewGoatCoreClient())
        await chrome.load()
        XCTAssertNil(chrome.lastLoadError)
        XCTAssertEqual(chrome.snapshot.gitStatus?.refName, "goat/thread-chrome")
        XCTAssertEqual(chrome.snapshot.terminalLiveCount, 1)
    }

    func testFindOpensAndASecondTapFocusesTheOpenBar() {
        let chrome = ThreadChromeViewModel(threadID: "t1", client: UnconfiguredGoatCoreClient())
        let message = ThreadMessageItem(id: "m1", role: .user, authorLabel: "You", body: "hello world", timestampLabel: "now", isStreaming: false)
        chrome.perform(.findInThread, destinations: .none, messages: [message])
        let find = chrome.findViewModel
        XCTAssertNotNil(find)
        let generation = find?.openGeneration ?? 0
        chrome.perform(.findInThread, destinations: .none, messages: [message])
        XCTAssertTrue(chrome.findViewModel === find)
        XCTAssertEqual(chrome.findViewModel?.openGeneration, generation + 1)
        chrome.closeFind()
        XCTAssertNil(chrome.findViewModel)
    }

    func testBoardNeedsABoardServiceAndAnAvailableBoard() async {
        let without = ThreadChromeViewModel(threadID: "t1", client: PreviewGoatCoreClient())
        await without.load()
        XCTAssertFalse(without.available(with: .none).contains(.openBoard))
        without.perform(.openBoard, destinations: .none, messages: [])
        XCTAssertNil(without.boardViewModel)

        let with = ThreadChromeViewModel(
            threadID: "t1", client: PreviewGoatCoreClient(), boardService: PreviewThreadBoardService()
        )
        with.perform(.openBoard, destinations: .none, messages: [])
        XCTAssertNil(with.boardViewModel, "no board before the host reports one")
        await with.load()
        XCTAssertTrue(with.available(with: .none).contains(.openBoard))
        with.perform(.openBoard, destinations: .none, messages: [])
        XCTAssertEqual(with.boardViewModel?.threadID, "t1")
        with.closeBoard()
        XCTAssertNil(with.boardViewModel)
    }

    func testQuickActionOnTheDefaultBranchAsksForConfirmation() {
        var confirmed: [ThreadGitStackedAction] = []
        var ran: [ThreadGitStackedAction] = []
        let destinations = ThreadChromeDestinations(
            runGitAction: { ran.append($0) },
            confirmGitAction: { confirmed.append($0) }
        )
        let snapshot = ThreadChromeSnapshot(
            threadID: "t1",
            gitStatus: ThreadGitStatusSummary(refName: "main", aheadCount: 1, isDefaultRef: true),
            gitPullSupported: true,
            canWriteSourceControl: true
        )
        XCTAssertTrue(destinations.perform(ThreadGitMenuLogic.quickIntent(for: snapshot)))
        XCTAssertEqual(confirmed, [.push])
        XCTAssertEqual(ran, [])
        XCTAssertFalse(ThreadChromeDestinations.none.perform(ThreadGitMenuLogic.quickIntent(for: snapshot)))
    }

    func testDestinationsRouteEveryNavigationAction() {
        var log: [String] = []
        let destinations = ThreadChromeDestinations(
            openFiles: { log.append("files") },
            openTerminal: { log.append("terminal:\($0 ?? "nil")") },
            closeTerminals: { log.append("close:\($0.joined(separator: ","))") },
            runProjectScript: { log.append("script:\($0)") }
        )
        XCTAssertTrue(destinations.perform(.openFiles))
        XCTAssertTrue(destinations.perform(.openTerminal(terminalID: nil)))
        XCTAssertTrue(destinations.perform(.openTerminal(terminalID: "a")))
        XCTAssertTrue(destinations.perform(.closeTerminals(["a", "b"])))
        XCTAssertTrue(destinations.perform(.runProjectScript(id: "test")))
        XCTAssertFalse(destinations.perform(.openReview))
        XCTAssertEqual(log, ["files", "terminal:nil", "terminal:a", "close:a,b", "script:test"])
        XCTAssertEqual(destinations.available, [.openFiles, .openTerminal, .closeTerminals, .runProjectScript])
    }
}

