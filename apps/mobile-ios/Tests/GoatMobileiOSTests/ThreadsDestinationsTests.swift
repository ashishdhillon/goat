import SwiftUI
import XCTest
@testable import GoatMobileiOSCore

/// The tab opens other lanes' screens through `GoatNavigator`, and only routes a registered screen draws.
@MainActor
final class ThreadsDestinationsTests: XCTestCase {
    func testNewThreadAppearsOnlyOnceADraftOrChooseProjectScreenIsRegistered() {
        let workspace = WorkspaceViewModel(client: PreviewGoatCoreClient(), identity: .preview)
        XCTAssertNil(ThreadsTabDestinations.workspaceDefaults(workspace).newThread,
                     "no draft screen yet: the empty state and dock offer no New thread")
        workspace.navigator.registry.register(.newTaskProject) { _ in Text("Choose project") }
        let destinations = ThreadsTabDestinations.workspaceDefaults(workspace)
        destinations.newThread?()
        XCTAssertEqual(workspace.navigator.path.last?.name, .newTaskProject)
    }

    func testTerminalRowsPushThreadTerminalForThatSession() throws {
        let workspace = WorkspaceViewModel(client: PreviewGoatCoreClient(), identity: .preview)
        XCTAssertNil(ThreadsTabDestinations.workspaceDefaults(workspace).openTerminal)
        workspace.navigator.registry.register(.threadTerminal) { _ in Text("Terminal") }
        let session = TerminalSessionItem(sessionID: "term-1", environmentID: "mac-studio", threadID: "thr-1",
                                          cwd: "/repo", status: .running,
                                          metadata: TerminalMetadata(title: "zsh", scrollbackLines: 0))
        try XCTUnwrap(ThreadsTabDestinations.workspaceDefaults(workspace).openTerminal)(session)
        XCTAssertEqual(workspace.navigator.path.last,
                       .threadTerminal(GoatThreadRef(environmentId: "mac-studio", threadId: "thr-1"),
                                       terminal: .existing(terminalId: "term-1")))
    }
}
