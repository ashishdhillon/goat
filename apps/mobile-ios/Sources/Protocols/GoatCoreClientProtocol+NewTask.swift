import Foundation

/// New-thread operations (S8c). They are protocol requirements, so a client that implements them is called through
/// the protocol; every client that does not (the unconfigured and cutover clients, test doubles) throws
/// `coreBindingNotAttached` from these defaults and the screens show the error instead of fake data.
extension GoatCoreClientProtocol {
    public func loadNewTaskContext() async throws -> NewTaskContextSnapshot {
        throw GoatCoreError.coreBindingNotAttached(operation: "loadNewTaskContext")
    }

    public func openScratchLocation(environmentId: String) async throws -> NewTaskStartLocation {
        throw GoatCoreError.coreBindingNotAttached(operation: "openScratchLocation(\(environmentId))")
    }

    public func loadNewTaskBranches(
        environmentId: String,
        cwd: String,
        query: String,
        refKind: NewTaskRefKind,
        cursor: Int?,
        refresh: Bool
    ) async throws -> NewTaskBranchPage {
        throw GoatCoreError.coreBindingNotAttached(operation: "loadNewTaskBranches(\(environmentId))")
    }

    public func switchNewTaskBranch(environmentId: String, cwd: String, refName: String) async throws -> String? {
        throw GoatCoreError.coreBindingNotAttached(operation: "switchNewTaskBranch(\(environmentId))")
    }

    public func enqueueNewThread(_ request: NewTaskEnqueueRequest) async throws -> GoatThreadRef {
        throw GoatCoreError.coreBindingNotAttached(operation: "enqueueNewThread(\(request.environmentId))")
    }

    public func newThreadEnqueueStatus(messageId: String) async throws -> GoatThreadRef? {
        throw GoatCoreError.coreBindingNotAttached(operation: "newThreadEnqueueStatus")
    }

    public var projectsManagerClient: (any ProjectsManagerClient)? { nil }
}
