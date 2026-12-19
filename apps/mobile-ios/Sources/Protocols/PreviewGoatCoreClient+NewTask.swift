import Foundation

/// Preview new-task data: two connected Macs and a relay machine, a few projects (one scratch, one cloning), paged
/// branches and an in-memory, idempotent new-thread outbox. Tests read the spies.
final class PreviewNewTaskBacking: @unchecked Sendable {
    let lock = NSLock()
    var context: NewTaskContextSnapshot = PreviewNewTaskBacking.sampleContext
    var branchesByCwd: [String: [NewTaskBranchRef]] = PreviewNewTaskBacking.sampleBranches
    var isAtRepositoryRootByCwd: [String: Bool?] = [:]
    var enqueuedByMessageID: [String: (GoatThreadRef, NewTaskEnqueueRequest)] = [:]
    var enqueueOrder: [String] = []
    var switchedRefs: [String] = []
    var branchReads: [String] = []
    var contextLoadCount = 0
    var pageSize = 20
    var projectsClient: (any ProjectsManagerClient)? = PreviewProjectsManagerClient()

    static var sampleContext: NewTaskContextSnapshot {
        let models = NewTaskEnvironmentModels(models: PreviewGoatCoreFixtures.sampleModels)
        return NewTaskContextSnapshot(
            environments: [
                NewTaskEnvironmentOption(id: "mac-studio", label: "mac-studio", kind: .desktop, isDefault: true),
                NewTaskEnvironmentOption(id: "macbookpro2", label: "macbookpro2", kind: .laptop),
                NewTaskEnvironmentOption(id: "cc-linux-01", label: "cc-linux-01", kind: .server, phase: .offline),
            ],
            projects: [
                NewTaskProjectOption(
                    id: "proj-goat", environmentId: "mac-studio", title: "goat", workspaceRoot: "/Users/jun/Developer/goat",
                    repositoryIdentity: "goat-si/goat", isPinned: true
                ),
                NewTaskProjectOption(
                    id: "proj-kim-wiki", environmentId: "mac-studio", title: "kim_wiki", workspaceRoot: "/Users/jun/kim_wiki",
                    repositoryIdentity: "jun/kim_wiki"
                ),
                NewTaskProjectOption(
                    id: "proj-goat-mbp", environmentId: "macbookpro2", title: "goat", workspaceRoot: "/Users/jun/src/goat",
                    repositoryIdentity: "goat-si/goat"
                ),
                NewTaskProjectOption(
                    id: newTaskNoProjectStartLocationID, environmentId: "mac-studio", title: "No project", workspaceRoot: "~",
                    isGitRepository: false, isScratch: true
                ),
            ],
            modelsByEnvironment: ["mac-studio": models, "macbookpro2": models],
            supportsAttachmentImport: false,
            maxAttachments: 10
        )
    }

    static var sampleBranches: [String: [NewTaskBranchRef]] {
        var local = [
            NewTaskBranchRef(name: "main", upstreamRef: "refs/remotes/origin/main", current: true, isDefault: true),
            NewTaskBranchRef(name: "goat2", upstreamRef: "refs/remotes/origin/goat2", worktreePath: "/Users/jun/.goat2/worktrees/goat2/goat2"),
        ]
        local += (1...24).map { NewTaskBranchRef(name: String(format: "feature/ios-%02d", $0)) }
        let remote = [
            NewTaskBranchRef(name: "origin/main", isRemote: true, remoteName: "origin", isDefault: true),
            NewTaskBranchRef(name: "origin/goat2", isRemote: true, remoteName: "origin"),
            NewTaskBranchRef(name: "origin/release/1.2", isRemote: true, remoteName: "origin"),
        ]
        return ["/Users/jun/Developer/goat": local + remote, "/Users/jun/src/goat": local + remote]
    }
}

extension PreviewGoatCoreClient {
    public func loadNewTaskContext() async throws -> NewTaskContextSnapshot {
        if let forcedError { throw forcedError }
        return newTask.lock.withLock {
            newTask.contextLoadCount += 1
            return newTask.context
        }
    }

    public func openScratchLocation(environmentId: String) async throws -> NewTaskStartLocation {
        if let forcedError { throw forcedError }
        return NewTaskStartLocation(environmentId: environmentId, projectId: newTaskNoProjectStartLocationID, cwd: "~")
    }

    public func loadNewTaskBranches(
        environmentId: String,
        cwd: String,
        query: String,
        refKind: NewTaskRefKind,
        cursor: Int?,
        refresh: Bool
    ) async throws -> NewTaskBranchPage {
        if let forcedError { throw forcedError }
        return newTask.lock.withLock {
            newTask.branchReads.append("\(cwd)|\(query)|\(refKind.rawValue)|\(cursor.map(String.init) ?? "-")|\(refresh)")
            let all = (newTask.branchesByCwd[cwd] ?? []).filter { ref in
                switch refKind {
                case .local: return !ref.isRemote
                case .remote: return ref.isRemote
                case .all: return true
                }
            }
            let matching = query.isEmpty ? all : all.filter { $0.name.localizedCaseInsensitiveContains(query) }
            let start = min(cursor ?? 0, matching.count)
            let end = min(start + newTask.pageSize, matching.count)
            let root = newTask.isAtRepositoryRootByCwd[cwd] ?? true
            return NewTaskBranchPage(
                refs: Array(matching[start..<end]),
                nextCursor: end < matching.count ? end : nil,
                isAtRepositoryRoot: root
            )
        }
    }

    public func switchNewTaskBranch(environmentId: String, cwd: String, refName: String) async throws -> String? {
        if let forcedError { throw forcedError }
        return newTask.lock.withLock {
            newTask.switchedRefs.append(refName)
            let local = refName.hasPrefix("origin/") ? String(refName.dropFirst("origin/".count)) : refName
            if var refs = newTask.branchesByCwd[cwd] {
                for index in refs.indices where !refs[index].isRemote {
                    refs[index].current = refs[index].name == local
                }
                if !refs.contains(where: { !$0.isRemote && $0.name == local }) {
                    refs.insert(NewTaskBranchRef(name: local, upstreamRef: "refs/remotes/\(refName)", current: true), at: 0)
                }
                newTask.branchesByCwd[cwd] = refs
            }
            return local
        }
    }

    public func enqueueNewThread(_ request: NewTaskEnqueueRequest) async throws -> GoatThreadRef {
        if let forcedError { throw forcedError }
        return newTask.lock.withLock {
            if let existing = newTask.enqueuedByMessageID[request.messageId] { return existing.0 }
            let ref = GoatThreadRef(environmentId: request.environmentId, threadId: request.threadId)
            newTask.enqueuedByMessageID[request.messageId] = (ref, request)
            newTask.enqueueOrder.append(request.messageId)
            return ref
        }
    }

    public func newThreadEnqueueStatus(messageId: String) async throws -> GoatThreadRef? {
        if let forcedError { throw forcedError }
        return newTask.lock.withLock { newTask.enqueuedByMessageID[messageId]?.0 }
    }

    public var projectsManagerClient: (any ProjectsManagerClient)? {
        newTask.lock.withLock { newTask.projectsClient }
    }

    // MARK: Test and preview controls

    public var newTaskContext: NewTaskContextSnapshot {
        get { newTask.lock.withLock { newTask.context } }
        set { newTask.lock.withLock { newTask.context = newValue } }
    }

    public var enqueuedNewThreadMessageIDs: [String] { newTask.lock.withLock { newTask.enqueueOrder } }

    public func enqueuedNewThreadRequest(messageId: String) -> NewTaskEnqueueRequest? {
        newTask.lock.withLock { newTask.enqueuedByMessageID[messageId]?.1 }
    }

    public var switchedNewTaskBranches: [String] { newTask.lock.withLock { newTask.switchedRefs } }
    public var newTaskBranchReads: [String] { newTask.lock.withLock { newTask.branchReads } }
    public var newTaskContextLoadCount: Int { newTask.lock.withLock { newTask.contextLoadCount } }

    public func setNewTaskBranches(_ refs: [NewTaskBranchRef], cwd: String, isAtRepositoryRoot: Bool? = true) {
        newTask.lock.withLock {
            newTask.branchesByCwd[cwd] = refs
            newTask.isAtRepositoryRootByCwd[cwd] = isAtRepositoryRoot
        }
    }

    public func setNewTaskBranchPageSize(_ size: Int) {
        newTask.lock.withLock { newTask.pageSize = max(1, size) }
    }

    public func setProjectsManagerClient(_ client: (any ProjectsManagerClient)?) {
        newTask.lock.withLock { newTask.projectsClient = client }
    }
}
