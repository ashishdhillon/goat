import Foundation
import XCTest
@testable import GoatMobileiOSCore

/// A failed first bot list must be retryable: RN's Try again re-runs the roster or ensure step
/// (GoatBotRouteScreen.tsx:266-283, GoatBotScreen.tsx:1113), so the screen reaches the bot instead of a spinner.
@MainActor
final class GoatBotFirstLoadRetryTests: XCTestCase {
    func testRetryAfterAFailedFirstListReloadsTheBotsAndOpensTheFirst() async throws {
        let service = ScriptedGoatBotService()
        await service.setError("listBots", GoatBotServiceError.failed("Computer offline"))
        let viewModel = GoatBotFullViewModel(service: service)
        await viewModel.start()
        XCTAssertEqual(viewModel.loadPhase, .failed("Computer offline"))
        XCTAssertNil(viewModel.bot)

        await service.setError("listBots", nil)
        viewModel.retry()
        await viewModel.loadTask?.value
        await viewModel.loadTask?.value

        let listed = await service.count("listBots")
        XCTAssertEqual(listed, 2)
        XCTAssertEqual(viewModel.bot?.id, GoatBotFullFixtures.bots.first?.id)
        XCTAssertEqual(viewModel.loadPhase, .loaded)
    }

    func testRetryAfterAnotherFailedListShowsTheNewError() async {
        let service = ScriptedGoatBotService()
        await service.setError("listBots", GoatBotServiceError.failed("Computer offline"))
        let viewModel = GoatBotFullViewModel(service: service)
        await viewModel.start()
        await service.setError("listBots", GoatBotServiceError.failed("Still offline"))
        viewModel.retry()
        await viewModel.loadTask?.value
        XCTAssertEqual(viewModel.loadPhase, .failed("Still offline"))
        XCTAssertNil(viewModel.bot)
    }
}
