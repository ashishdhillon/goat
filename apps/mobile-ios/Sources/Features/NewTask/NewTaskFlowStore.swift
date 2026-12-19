import Foundation
import Observation

/// An alert the new-task flow asks the screen on top to show (RN `Dialog.alert`).
public struct NewTaskFlowAlert: Identifiable, Sendable, Equatable {
    public enum Action: String, Sendable, Equatable {
        case cancel
        case useWithoutProject
        case clone
    }

    public let id = UUID()
    public var title: String
    public var message: String?
    /// Buttons after the default OK; empty means a single OK.
    public var actions: [Action]

    public init(title: String, message: String? = nil, actions: [Action] = []) {
        self.title = title
        self.message = message
        self.actions = actions
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.title == rhs.title && lhs.message == rhs.message && lhs.actions == rhs.actions
    }
}

/// RN `LinkedDraftRequest` (`usePromptLinkResolver.ts`).
struct NewTaskLinkedDraftRequest: Sendable, Equatable {
    var prompt: LinkedPrompt?
    var provider: String?
    var model: String?
    var pullRequest: PromptLinkPullRequest?
}

/// The one owner of new-task state for the workspace, standing in for RN's `NewTaskFlowProvider`: the projects and
/// machines snapshot, which draft the new-task routes act on (they carry no draft id, as in RN), branch checkouts
/// that outlive their screen, crash reconciliation of submitted drafts, and prompt links.
@MainActor
@Observable
public final class NewTaskFlowStore {
    public let client: any GoatCoreClientProtocol
    public let store: NewTaskDraftStore
    @ObservationIgnored let makeID: @Sendable () -> String
    /// Opens a route the flow decides on (a prompt-link draft, Add project). Set by the registration.
    @ObservationIgnored public var openRoute: @MainActor (GoatRoute) -> Void = { _ in }
    /// Whether Add project's destination screen is registered (enables Clone for a missing repository).
    @ObservationIgnored public var canOpenAddProject: @MainActor () -> Bool = { false }

    public private(set) var context: NewTaskContextSnapshot?
    public private(set) var contextLoadError: String?
    public private(set) var isLoadingContext = false
    /// A load was cancelled or failed; the next new-task screen to appear loads again.
    public private(set) var needsContextReload = true
    /// The draft the new-task routes (project, environment, branch, files, settings) act on.
    public var activeDraftId: String?
    public private(set) var checkoutsInFlight: Set<String> = []
    public private(set) var checkoutErrors: [String: String] = [:]
    public var alert: NewTaskFlowAlert?
    /// Prompt-link notices per draft (RN `showPromptLinkNotice`), shown above the draft composer.
    public internal(set) var draftNotices: [String: String] = [:]
    /// A prompt link waiting for the snapshot or a connecting machine (RN waitingForShells).
    public internal(set) var pendingPromptLink: Result<NewThreadLink, PromptLinkError>?

    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var checkoutTasks: [String: Task<NewTaskBranchRef?, Never>] = [:]
    @ObservationIgnored var missingRepository: (PromptLinkRepository, NewTaskLinkedDraftRequest)?

    public init(
        client: any GoatCoreClientProtocol,
        store: NewTaskDraftStore,
        makeID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() }
    ) {
        self.client = client
        self.store = store
        self.makeID = makeID
    }

    // MARK: Context

    /// Loads the projects and machines. A newer load wins; a cancelled or failed one leaves `needsContextReload`.
    public func loadContext() async {
        loadGeneration &+= 1
        let generation = loadGeneration
        isLoadingContext = true
        do {
            let snapshot = try await client.loadNewTaskContext()
            guard generation == loadGeneration else { return }
            context = snapshot
            contextLoadError = nil
            isLoadingContext = false
            needsContextReload = false
            processPendingPromptLink()
        } catch {
            guard generation == loadGeneration else { return }
            isLoadingContext = false
            needsContextReload = true
            if !(error is CancellationError) && !Task.isCancelled {
                contextLoadError = error.localizedDescription
            }
        }
    }

    /// Called when a new-task screen appears: loads when nothing loaded yet or the last load did not finish.
    public func reloadIfNeeded() async {
        guard needsContextReload, !isLoadingContext else { return }
        await loadContext()
    }

    public var isAnyEnvironmentConnecting: Bool {
        context?.environments.contains { $0.phase == .connecting || $0.phase == .reconnecting } ?? false
    }

    // MARK: Drafts

    /// RN keeps the draft id in the route's draft params; a route without one uses its request id.
    public static func draftID(for draft: GoatThreadDraft) -> String {
        draft.extras["draftId"] ?? draft.requestId
    }

    /// Makes `draft` the active draft, creating its record with the route's machine and project when it is new.
    @discardableResult
    public func activate(_ draft: GoatThreadDraft) -> String {
        let draftId = Self.draftID(for: draft)
        if store.record(draftId) == nil {
            store.update(draftId) { record in
                record.environmentId = draft.environmentId
                record.projectId = draft.projectId
            }
        }
        activeDraftId = draftId
        return draftId
    }

    public var activeRecord: NewTaskDraftRecord? {
        activeDraftId.flatMap { store.record($0) }
    }

    public func project(for record: NewTaskDraftRecord) -> NewTaskProjectOption? {
        context?.project(environmentId: record.environmentId, projectId: record.projectId)
    }

    public func environment(for record: NewTaskDraftRecord) -> NewTaskEnvironmentOption? {
        context?.environment(record.environmentId)
    }

    /// A new draft route for a machine and project (RN `createNewTaskDraft` + Thread draft params).
    public func newDraftRoute(environmentId: String?, projectId: String?, title: String? = nil, extras: [String: String] = [:]) -> GoatRoute {
        let draftId = makeID()
        store.update(draftId) { record in
            record.environmentId = environmentId
            record.projectId = projectId
        }
        activeDraftId = draftId
        var params = extras
        params["draftId"] = draftId
        if let title { params["title"] = title }
        return .thread(.draft(GoatThreadDraft(
            requestId: draftId,
            environmentId: environmentId,
            projectId: projectId,
            defaultMachine: false,
            extras: params
        )))
    }

    /// RN Choose project with a draft open: the same draft moves to the project (`retargetSavedNewTaskDraft`,
    /// `NewTaskRouteScreen.tsx:480-514`); without one a new draft opens. Returns the route to show, or nil when the
    /// open draft was retargeted in place (the picker goes back to it).
    public func chooseProject(environmentId: String, projectId: String) -> GoatRoute? {
        if let draftId = activeDraftId, store.record(draftId) != nil {
            store.retarget(draftId, environmentId: environmentId, projectId: projectId)
            return nil
        }
        return newDraftRoute(environmentId: environmentId, projectId: projectId)
    }

    /// The Add project hand-off (#6549 `NewTaskDraftHandoff`, RN `openNewTaskDraft`). A prompt link waiting on that
    /// clone fills the new draft.
    public func openDraft(from handoff: NewTaskDraftHandoff) -> GoatRoute {
        var extras: [String: String] = [:]
        if handoff.cloning { extras["cloning"] = "1" }
        let route = newDraftRoute(
            environmentId: handoff.environmentID,
            projectId: handoff.projectID,
            title: handoff.title,
            extras: extras
        )
        if let draftId = activeDraftId, let (repository, request) = missingRepository,
           repository.name.caseInsensitiveCompare(handoff.title) == .orderedSame
            || handoff.title.lowercased().hasSuffix(repository.name.lowercased()) {
            missingRepository = nil
            fill(draftId: draftId, environmentId: handoff.environmentID, request: request)
        }
        return route
    }

    public func dismissNotice(draftId: String) {
        draftNotices[draftId] = nil
    }

    func setDraftNotice(_ notice: String, draftId: String) {
        draftNotices[draftId] = notice
    }

    func setMissingRepository(_ repository: PromptLinkRepository, _ request: NewTaskLinkedDraftRequest) {
        missingRepository = (repository, request)
    }

    func takeMissingRepository() -> (PromptLinkRepository, NewTaskLinkedDraftRequest)? {
        defer { missingRepository = nil }
        return missingRepository
    }

    // MARK: Branch checkout

    public func isCheckingOut(_ draftId: String?) -> Bool {
        guard let draftId else { return false }
        return checkoutsInFlight.contains(draftId)
    }

    /// RN `selectBranch` (`NewTaskContextPickerScreens.tsx:396-463`). Worktree picks and picks needing no checkout are
    /// saved at once. A local checkout runs in a task this store holds, so it finishes and is saved to the draft even
    /// when the branch screen is gone. Returns true when the draft now uses the branch; false when refused (no write
    /// scope, already checking out) or failed (`checkoutErrors`).
    @discardableResult
    public func selectBranch(_ branch: NewTaskBranchRef, draftId: String) async -> Bool {
        guard let record = store.record(draftId), !checkoutsInFlight.contains(draftId) else { return false }
        let mode = record.workspace.mode
        let needsCheckout = shouldCheckoutNewTaskBranch(
            branchIsCurrent: branch.current,
            branchWorktreePath: branch.worktreePath,
            workspaceMode: mode
        )
        guard needsCheckout else {
            saveBranch(branch, draftId: draftId)
            return true
        }
        let environmentId = record.environmentId
        guard canWriteSourceControl(environmentId) else { return false }
        checkoutsInFlight.insert(draftId)
        checkoutErrors[draftId] = nil
        let project = project(for: record)
        let client = client
        let task = Task { @MainActor [weak self] () -> NewTaskBranchRef? in
            do {
                return try await checkoutNewTaskBranch(
                    branch: branch,
                    project: project,
                    workspaceMode: mode,
                    canWriteSourceControl: { @MainActor [weak self] in self?.canWriteSourceControl(environmentId) ?? false },
                    client: client
                )
            } catch {
                self?.checkoutErrors[draftId] = error.localizedDescription
                return nil
            }
        }
        checkoutTasks[draftId] = task
        let result = await task.value
        checkoutTasks[draftId] = nil
        checkoutsInFlight.remove(draftId)
        guard let result else { return false }
        saveBranch(result, draftId: draftId)
        return true
    }

    private func canWriteSourceControl(_ environmentId: String?) -> Bool {
        context?.environment(environmentId)?.canWriteSourceControl ?? false
    }

    private func saveBranch(_ branch: NewTaskBranchRef, draftId: String) {
        store.update(draftId) { record in
            record.workspace.branch = branch
            if record.workspace.mode == .local { record.workspace.worktreePath = branch.worktreePath }
        }
    }

    // MARK: Crash reconciliation

    /// A draft whose first message the outbox already committed (the app stopped before the draft was cleared) is
    /// cleared now; one the outbox never saw stays and its next send reuses the same ids.
    public func reconcilePendingSubmissions() async {
        for record in store.records {
            guard let pending = record.pendingSubmission else { continue }
            let committed = try? await client.newThreadEnqueueStatus(messageId: pending.messageId)
            guard committed != nil else { continue }
            store.completeSubmission(record.draftId, messageId: pending.messageId)
        }
    }
}
