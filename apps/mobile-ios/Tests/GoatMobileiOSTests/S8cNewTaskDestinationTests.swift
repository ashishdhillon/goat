import XCTest
@testable import GoatMobileiOSCore

final class S8cNewTaskDestinationTests: XCTestCase {
    func testNoProjectPrefersListEnvironment() {
        let input = NewTaskDestinationInput(projects: [], scopes: [], connectedEnvironmentIds: ["a", "b"], requestId: "r", listEnvironmentId: "b")
        XCTAssertEqual(newTaskDestinationRoute(input), .thread(.draft(.init(requestId: "r", environmentId: "b", projectId: newTaskNoProjectStartLocationID))))
    }
}
