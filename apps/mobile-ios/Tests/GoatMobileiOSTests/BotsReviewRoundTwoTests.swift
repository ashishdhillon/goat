import Foundation
import SwiftUI
import XCTest
@testable import GoatMobileiOSCore

/// Review round 2 fixes for the Bots tab.
@MainActor
final class BotsReviewRoundTwoTests: XCTestCase {
    /// A bot tap opens GoatBot once registered; until then the bot's own conversation opens; a bot with no
    /// conversation stays put (BotsTabScreen.tsx:106-115,495-510).
    func testBotTapTarget() {
        XCTAssertEqual(
            BotTapTarget.resolve(goatBotAvailable: true, isMain: false, botID: "b1", conversationThreadID: "t1"),
            .goatBot(botID: "b1")
        )
        XCTAssertEqual(
            BotTapTarget.resolve(goatBotAvailable: true, isMain: true, botID: "bot-main", conversationThreadID: nil),
            .goatBot(botID: nil)
        )
        XCTAssertEqual(
            BotTapTarget.resolve(goatBotAvailable: false, isMain: false, botID: "b1", conversationThreadID: "t1"),
            .conversation(threadID: "t1")
        )
        XCTAssertEqual(
            BotTapTarget.resolve(goatBotAvailable: false, isMain: false, botID: "b1", conversationThreadID: nil),
            .none
        )
    }

    /// The attached routes report whether GoatBot is registered.
    func testRoutesReportGoatBotRegistration() {
        let registry = GoatDestinationRegistry()
        let navigator = GoatNavigator(registry: registry, effects: .none, onUnregisteredRoute: { _ in })
        let workspace = WorkspaceViewModel(client: PreviewGoatCoreClient(), identity: .preview, navigator: navigator)
        let routes = BotsTabRoutes.attached(to: workspace)
        XCTAssertFalse(routes.canOpenGoatBot())
        registry.register(.goatBot) { _ in Text("GoatBot") }
        XCTAssertTrue(routes.canOpenGoatBot())
    }

    /// A late create answer opens nothing once the person has moved on: a tab switch leaves the Bots tab mounted
    /// but changes where they are (RN whereNow, BotsTabScreen.tsx:653-667).
    func testScreenLocationChangesWhenThePersonMovesOn() {
        let registry = GoatDestinationRegistry()
        registry.register(.thread) { _ in Text("Thread") }
        let navigator = GoatNavigator(registry: registry, effects: .none, onUnregisteredRoute: { _ in })
        let tapped = BotsScreenLocation(navigator)
        XCTAssertEqual(BotsScreenLocation(navigator), tapped)
        navigator.selectTab(.threads)
        XCTAssertNotEqual(BotsScreenLocation(navigator), tapped)
        navigator.selectTab(.bots)
        XCTAssertEqual(BotsScreenLocation(navigator), tapped)
        navigator.navigate(.thread(.existing(GoatThreadRef(environmentId: "m", threadId: "t"))))
        XCTAssertNotEqual(BotsScreenLocation(navigator), tapped)
    }
}
