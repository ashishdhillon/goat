import XCTest
@testable import GoatMobileiOSCore

@MainActor
final class DecisionsRouteTests: XCTestCase {
    func testDecisionsRouteIsRegistered() {
        let workspace = WorkspaceViewModel(client: PreviewGoatCoreClient(), identity: .preview)
        GoatAppDestinations.register(into: workspace.navigator.registry, workspace: workspace)
        XCTAssertTrue(workspace.navigator.canOpen(.decisions))
    }
}
