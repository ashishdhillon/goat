import Foundation
import SwiftUI
import XCTest
@testable import GoatMobileiOSCore

/// U1-31 / U2-27: the app registers SettingsDecisionInbox, so the Inbox clock pushes it (InboxTabScreen.tsx:384-387).
@MainActor
final class DecisionInboxRouteRegistrationTests: XCTestCase {
    func testAppRegistersDecisionInboxAndTheClockPushesIt() throws {
        let navigator = GoatNavigator(registry: GoatDestinationRegistry(), effects: .none, onUnregisteredRoute: { route in
            XCTFail("Unregistered route \(route.name.rawValue)")
        })
        let workspace = WorkspaceViewModel(client: PreviewGoatCoreClient(), identity: .preview, navigator: navigator)
        GoatAppDestinations.register(into: navigator.registry, workspace: workspace)
        XCTAssertTrue(navigator.canOpen(.settingsDecisionInbox))
        InboxRoutes.workspaceDefault(workspace).openDecisionInbox?()
        let route = try XCTUnwrap(GoatRoute.settingsPageRoute(.settingsDecisionInbox))
        XCTAssertEqual(navigator.path, [route])
        XCTAssertNotNil(navigator.registry.view(for: route))
    }

    func testServiceFollowsTheWorkspaceClient() {
        XCTAssertTrue(DecisionInboxRouteScreen.service(for: PreviewGoatCoreClient()) is PreviewDecisionHistoryService)
        XCTAssertTrue(DecisionInboxRouteScreen.service(for: UnconfiguredGoatCoreClient()) is ClientDecisionHistoryService)
    }

    /// The shipping service lists the client's machines and fails closed on the decision list it cannot load yet.
    func testShippingServiceUsesClientMachinesAndFailsClosed() async throws {
        let client = PreviewGoatCoreClient()
        let machines = try await client.loadWorkspaceSnapshot().machines
        let service = ClientDecisionHistoryService(client: client)
        let targets = await service.loadTargets()
        XCTAssertEqual(targets.hasPairedMachines, !machines.isEmpty)
        XCTAssertEqual(targets.environments.map(\.id), machines.map(\.id))
        do {
            _ = try await service.loadDecisions(environmentID: "mac-studio", includeClosed: false, limit: 100)
            XCTFail("No decision-items call exists yet; the list must fail closed")
        } catch {
            XCTAssertEqual(error as? GoatCoreError, .coreBindingNotAttached(operation: "loadDecisions(mac-studio)"))
        }
        let unattached = await ClientDecisionHistoryService(client: UnconfiguredGoatCoreClient()).loadTargets()
        XCTAssertFalse(unattached.hasPairedMachines)
    }
}
