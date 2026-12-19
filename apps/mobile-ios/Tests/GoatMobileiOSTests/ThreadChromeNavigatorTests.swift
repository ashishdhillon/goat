import SwiftUI
import XCTest
@testable import GoatMobileiOSCore

/// The thread chrome through the shell navigator: a control exists only while its route has a screen.
@MainActor
final class ThreadChromeNavigatorTests: XCTestCase {
    private let ref = GoatThreadRef(environmentId: "mac-1", threadId: "t1")

    private func navigator(registering names: [GoatRouteName]) -> GoatNavigator {
        let registry = GoatDestinationRegistry()
        for name in names {
            registry.register(name) { _ in Text(name.rawValue) }
        }
        return GoatNavigator(registry: registry, onUnregisteredRoute: { _ in })
    }

    func testNothingRegisteredLeavesEveryRoutedControlOut() {
        let destinations = ThreadChromeDestinations.routed(through: navigator(registering: []), thread: ref)
        XCTAssertEqual(destinations.available, [])
    }

    func testRegisteredRoutesAppearAndPushRNRoutes() {
        let nav = navigator(registering: [.threadFiles, .threadTerminal])
        let destinations = ThreadChromeDestinations.routed(through: nav, thread: ref)
        XCTAssertEqual(destinations.available, [.openFiles, .openTerminal, .openNewTerminal, .runProjectScript])

        destinations.perform(.openFiles)
        destinations.perform(.openTerminal(terminalID: "term-2"))
        destinations.perform(.runProjectScript(id: "test"))
        destinations.perform(.openNewTerminal)
        XCTAssertEqual(nav.path, [
            .threadFiles(ref),
            .threadTerminal(ref, terminal: .existing(terminalId: "term-2")),
            .threadTerminal(ref, terminal: .projectScript(scriptId: "test")),
            .threadTerminal(ref, terminal: .new),
        ])
    }

    func testReviewAndMoreFollowTheirRoutes() {
        let nav = navigator(registering: [.threadReview, .gitOverview])
        let destinations = ThreadChromeDestinations.routed(through: nav, thread: ref)
        XCTAssertEqual(destinations.available, [.openReview, .openGitOverview])
        destinations.perform(.openReview)
        XCTAssertEqual(nav.path, [.threadReview(ref)])
        destinations.perform(.openGitOverview)
        XCTAssertEqual(nav.presentations.last?.root, .gitOverview(ref))
    }

    func testNewTaskWaitsForTheDraftScreen() {
        let registry = GoatDestinationRegistry()
        registry.registerPartial(.thread) { route in
            guard case .thread(.existing) = route else { return nil }
            return AnyView(Text("thread"))
        }
        let nav = GoatNavigator(registry: registry, onUnregisteredRoute: { _ in })
        XCTAssertNil(ThreadChromeDestinations.routed(through: nav, thread: ref).startNewTask)
        registry.register(.thread) { _ in Text("any thread") }
        XCTAssertNotNil(ThreadChromeDestinations.routed(through: nav, thread: ref).startNewTask)
    }
}
