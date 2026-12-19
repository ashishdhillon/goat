import XCTest
@testable import GoatMobileiOSCore

final class S8cNewTaskCheckoutTests: XCTestCase {
    func testRefreshReusesCurrentAndRemotePrefix() async throws {
        let client = PreviewGoatCoreClient()
        let project = NewTaskProjectOption(id: "p", environmentId: "e", title: "p", workspaceRoot: "/p")
        client.setNewTaskBranches([NewTaskBranchRef(name: "topic/a", upstreamRef: "refs/remotes/team/origin/topic/a", current: true, worktreePath: "/old")], cwd: "/p")
        let result = try await checkoutNewTaskBranch(branch: .init(name: "team/origin/topic/a", isRemote: true, remoteName: "team/origin"), project: project, workspaceMode: .local, canWriteSourceControl: { true }, client: client)
        XCTAssertEqual(result?.name, "topic/a")
        XCTAssertNil(result?.worktreePath)
        XCTAssertEqual(client.newTaskBranchReads, ["/p|topic/a|local|-|true"])
        XCTAssertTrue(client.switchedNewTaskBranches.isEmpty)
    }

    func testDeniedWriteDoesNotRead() async throws {
        let client = PreviewGoatCoreClient()
        let project = NewTaskProjectOption(id: "p", environmentId: "e", title: "p", workspaceRoot: "/p")
        let result = try await checkoutNewTaskBranch(branch: .init(name: "next"), project: project, workspaceMode: .local, canWriteSourceControl: { false }, client: client)
        XCTAssertNil(result)
        XCTAssertTrue(client.newTaskBranchReads.isEmpty)
    }
}
