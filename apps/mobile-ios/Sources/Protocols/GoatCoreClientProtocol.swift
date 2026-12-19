import Foundation

/// Strictly typed async protocol seam decoupling SwiftUI views/ViewModels from `M1-INT` UniFFI bindings
/// (`WorkspaceStoreHandle`, `ConnectionSupervisorHandle`, `ThreadSessionHandle`, `ComposerOutboxHandle`)
/// and `M2-A` `GoatMobileKit`.
public protocol GoatCoreClientProtocol: Sendable {
    // Workspace & Connections
    func loadWorkspaceSnapshot() async throws -> WorkspaceSnapshot
    func selectMachine(id: String) async throws -> WorkspaceSnapshot
    func reconnectMachine(id: String) async throws -> MachineSummary
    func removeMachine(id: String) async throws -> WorkspaceSnapshot
    func pairMachine(input: PairingMethodInput) async throws -> MachineSummary

    // Bots
    func launchBotPrompt(botID: String, prompt: String, modelID: String?) async throws -> ThreadSummary

    // Threads (FTS search, filters, pin/archive/unarchive, keyset pagination)
    func searchThreads(query: ThreadSearchQuery) async throws -> ThreadPageResult
    func setThreadPinned(threadID: String, isPinned: Bool) async throws -> ThreadSummary
    func setThreadArchived(threadID: String, isArchived: Bool) async throws -> ThreadSummary

    // Priority Inbox
    func resolveDecision(decisionID: String, action: InboxDecisionAction) async throws
    func answerDecision(decisionID: String, answer: String) async throws
    func snoozeInboxItem(itemID: String, durationLabel: String) async throws
    func unsnoozeInboxItem(itemID: String) async throws
    func markInboxItemRead(itemID: String) async throws
    func markAllInboxRead() async throws

    // Thread Detail & Composer
    func loadThreadDetail(threadID: String, machineID: String?) async throws -> ThreadDetailSnapshot
    func sendMessage(
        threadID: String,
        text: String,
        attachments: [ComposerAttachmentItem],
        configuration: ComposerConfiguration?
    ) async throws -> ThreadMessageItem
    func stopThreadRun(threadID: String) async throws -> ThreadDetailSnapshot
    /// Sends a composer message with an explicit dispatch (RN `message.dispatch`, `commands.ts:713-809`).
    func dispatchMessage(
        threadID: String,
        text: String,
        attachments: [ComposerAttachmentItem],
        configuration: ComposerConfiguration?,
        dispatchMode: ComposerDispatchMode
    ) async throws -> ComposerDispatchResult
    /// Continues a resumable run or releases a held queue (RN `resume-thread.ts:70-108`).
    func resumeThread(threadID: String) async throws -> ThreadDetailSnapshot
    /// Forks or reuses the thread's side chat child, starts the prompt there and returns the child
    /// (RN forkAsSideChat / create + startTurn, useSideChatCommand.ts:225-326).
    func startSideChat(threadID: String, prompt: String) async throws -> ThreadSummary
    func updateComposerConfiguration(threadID: String, configuration: ComposerConfiguration) async throws -> ComposerConfiguration
    func queueOutboxMessage(
        threadID: String,
        text: String,
        attachments: [ComposerAttachmentItem]
    ) async throws -> OutboxMessageEntry
    func retryOutboxMessage(entryID: String) async throws -> ThreadMessageItem
    func cancelOutboxMessage(entryID: String) async throws

    // Library & Settings
    func loadLibrarySettings(identity: GoatAppIdentity) async throws -> LibrarySettingsSnapshot
    func updateNotificationPrivacy(_ mode: NotificationPrivacyMode) async throws -> NotificationPrivacyMode
    func updateAppearancePreference(_ preference: AppearancePreference) async throws -> AppearancePreference
    func clearVolatileCache() async throws -> StorageCacheBreakdown

    // M4-A Developer Surfaces (Diff Viewer, Files Browser, Terminal, Pull Requests)
    func loadDiffSnapshot(threadID: String?, scope: DiffScope) async throws -> DiffSnapshot
    func loadDiffFile(threadID: String?, scope: DiffScope, path: String) async throws -> DiffFileDetail
    func toggleDiffFileReviewed(threadID: String?, scope: DiffScope, path: String) async throws -> Bool
    func loadDiffReviewComments(threadID: String?, path: String) async throws -> [PrReviewCommentItem]

    func loadFilesSnapshot(threadID: String?, dirPath: String) async throws -> FilesSnapshot
    func setDirectoryExpanded(threadID: String?, dirPath: String, expanded: Bool) async throws -> FilesSnapshot
    func loadFilePreview(threadID: String?, path: String, startLine: Int, endLine: Int) async throws -> FilePreviewResult
    func searchFiles(threadID: String?, query: String, limit: Int) async throws -> [FileSearchMatchItem]
    func invalidateFilePath(threadID: String?, path: String) async throws -> FilesSnapshot

    // MARK: Files host operations (s6b)
    /// RN `useWorkspaceNewFolder.tsx:23-25,62` creates a workspace directory.
    func createDirectory(scope: FilesScope, path: String) async throws
    /// RN `ThreadFilesRouteScreen.tsx:615,976-985` reads text and its truncation flag.
    func loadFileContent(scope: FilesScope, path: String) async throws -> GoatFileContent
    /// RN `ThreadFilesRouteScreen.tsx:636-649` resolves an image asset URL.
    func fileAssetURL(scope: FilesScope, path: String) async throws -> URL
    /// RN `ThreadFilesRouteScreen.tsx:557-562,619` distinguishes directories from files.
    func fileKind(scope: FilesScope, path: String) async throws -> FileEntryKind
    /// RN `useWorkspaceNewFolder.tsx:23-25` requires filesystem:write.
    func canWriteFiles(scope: FilesScope) async throws -> Bool
    /// RN `useFileTreeEntries.ts` / `FileTreeBrowser.tsx` read the tree of the screen's scope (project or thread folder).
    func loadFilesSnapshot(scope: FilesScope, dirPath: String) async throws -> FilesSnapshot
    func setDirectoryExpanded(scope: FilesScope, dirPath: String, expanded: Bool) async throws -> FilesSnapshot
    func searchFiles(scope: FilesScope, query: String, limit: Int) async throws -> [FileSearchMatchItem]
    func invalidateFilePath(scope: FilesScope, path: String) async throws -> FilesSnapshot

    func loadTerminalSnapshot(threadID: String?) async throws -> TerminalSnapshot
    func selectTerminalSession(sessionID: String) async throws -> TerminalSnapshot
    func createTerminalSession(threadID: String?, cwd: String?, title: String?) async throws -> TerminalSessionItem
    func sendTerminalInput(sessionID: String, input: String) async throws -> TerminalSessionItem
    func clearTerminalScrollback(sessionID: String) async throws -> TerminalSessionItem
    func reconnectTerminalSession(sessionID: String) async throws -> TerminalSessionItem
    func closeTerminalSession(sessionID: String) async throws -> TerminalSnapshot

    // MARK: Terminal host operations (s6b)
    /// RN ThreadTerminalRouteScreen.tsx streams PTY output to NativeTerminalSurface.
    func subscribeTerminalOutput(sessionID: String) async throws -> AsyncThrowingStream<Data, any Error>
    /// RN ThreadTerminalRouteScreen.tsx:117-129 checks read and operation access.
    func terminalAccess(environmentID: String) async throws -> TerminalAccess
    /// RN ThreadTerminalRouteScreen.tsx:123-140 opens the resolved terminal ID.
    func openTerminal(threadID: String?, terminalID: String) async throws -> TerminalSnapshot
    /// RN ThreadTerminalRouteScreen.tsx:203,600 resizes the shared PTY grid.
    func resizeTerminal(sessionID: String, cols: Int, rows: Int) async throws -> TerminalSessionItem
    /// RN ThreadRouteScreen.tsx:883-950 stages and launches the selected project script.
    func runTerminalProjectScript(threadID: String?, scriptID: String) async throws -> TerminalSnapshot

    func loadPullRequests(filter: PrFilter) async throws -> PrSnapshot
    func loadPullRequestDetail(prID: String) async throws -> PrDetailItem
    func setPullRequestWatched(prID: String, watched: Bool) async throws -> PrSummaryItem
    func performPullRequestAction(prID: String, action: PrActionKind) async throws -> PrDetailItem

    /// The thread screen's header data (git status, workspace, terminals, board, side chat).
    func loadThreadChrome(threadID: String) async throws -> ThreadChromeSnapshot
    /// Projects, machines and models a new thread can use (RN environment projects + connections).
    func loadNewTaskContext() async throws -> NewTaskContextSnapshot
    /// RN `projectEnvironment.openScratch` `{ environmentId, input: {} }`.
    func openScratchLocation(environmentId: String) async throws -> NewTaskStartLocation
    /// RN `vcsEnvironment.readRefs` `{ environmentId, input: { cwd, query, refKind, cursor | refresh } }`.
    func loadNewTaskBranches(
        environmentId: String,
        cwd: String,
        query: String,
        refKind: NewTaskRefKind,
        cursor: Int?,
        refresh: Bool
    ) async throws -> NewTaskBranchPage
    /// RN `vcsEnvironment.switchRef` `{ environmentId, input: { cwd, refName } }`; returns the ref name Git reports.
    func switchNewTaskBranch(environmentId: String, cwd: String, refName: String) async throws -> String?
    /// RN `enqueueThreadOutboxMessage` for a new thread (`NewTaskDraftScreen.tsx:901-917`). Returns only after the
    /// pending first message is committed to the device's local outbox, which survives a restart and delivers later
    /// (offline included). On return the outbox owns the attachment files: it has copied them into its own storage,
    /// so the draft may delete its copies. Idempotent by `messageId`: a repeat returns the same thread and adds nothing.
    func enqueueNewThread(_ request: NewTaskEnqueueRequest) async throws -> GoatThreadRef
    /// The thread a previously enqueued `messageId` created, or nil when the outbox never committed it (startup
    /// reconciliation after a crash between enqueue and draft cleanup).
    func newThreadEnqueueStatus(messageId: String) async throws -> GoatThreadRef?
    /// The 12C Add project client, when this core can manage projects; nil hides Add new project.
    var projectsManagerClient: (any ProjectsManagerClient)? { get }
}

public extension GoatCoreClientProtocol {
    /// Clients without a core binding have no header data: throw like every unbound operation.
    func loadThreadChrome(threadID: String) async throws -> ThreadChromeSnapshot {
        throw GoatCoreError.coreBindingNotAttached(operation: "loadThreadChrome")
    }

    func subscribeTerminalOutput(sessionID: String) async throws -> AsyncThrowingStream<Data, any Error> {
        throw GoatCoreError.coreBindingNotAttached(operation: "subscribeTerminalOutput")
    }

    func createDirectory(scope: FilesScope, path: String) async throws {
        throw GoatCoreError.coreBindingNotAttached(operation: "createDirectory")
    }

    func loadFileContent(scope: FilesScope, path: String) async throws -> GoatFileContent {
        throw GoatCoreError.coreBindingNotAttached(operation: "loadFileContent")
    }

    func fileAssetURL(scope: FilesScope, path: String) async throws -> URL {
        throw GoatCoreError.coreBindingNotAttached(operation: "fileAssetURL")
    }

    func fileKind(scope: FilesScope, path: String) async throws -> FileEntryKind {
        throw GoatCoreError.coreBindingNotAttached(operation: "fileKind")
    }

    func canWriteFiles(scope: FilesScope) async throws -> Bool {
        throw GoatCoreError.coreBindingNotAttached(operation: "canWriteFiles")
    }

    /// A thread-only scope is what the thread-keyed calls serve; any other scope needs a bound client.
    func loadFilesSnapshot(scope: FilesScope, dirPath: String) async throws -> FilesSnapshot {
        guard scope.isThreadOnly else { throw GoatCoreError.coreBindingNotAttached(operation: "loadFilesSnapshot(scope:)") }
        return try await loadFilesSnapshot(threadID: scope.threadId, dirPath: dirPath)
    }

    func setDirectoryExpanded(scope: FilesScope, dirPath: String, expanded: Bool) async throws -> FilesSnapshot {
        guard scope.isThreadOnly else { throw GoatCoreError.coreBindingNotAttached(operation: "setDirectoryExpanded(scope:)") }
        return try await setDirectoryExpanded(threadID: scope.threadId, dirPath: dirPath, expanded: expanded)
    }

    func searchFiles(scope: FilesScope, query: String, limit: Int) async throws -> [FileSearchMatchItem] {
        guard scope.isThreadOnly else { throw GoatCoreError.coreBindingNotAttached(operation: "searchFiles(scope:)") }
        return try await searchFiles(threadID: scope.threadId, query: query, limit: limit)
    }

    func invalidateFilePath(scope: FilesScope, path: String) async throws -> FilesSnapshot {
        guard scope.isThreadOnly else { throw GoatCoreError.coreBindingNotAttached(operation: "invalidateFilePath(scope:)") }
        return try await invalidateFilePath(threadID: scope.threadId, path: path)
    }


    /// Convenience overload matching M2-B signature for plain-text sends.
    func sendMessage(threadID: String, text: String) async throws -> ThreadMessageItem {
        try await sendMessage(threadID: threadID, text: text, attachments: [], configuration: nil)
    }

    /// Convenience overload matching M2-B signature when machine scope is implicit.
    func loadThreadDetail(threadID: String) async throws -> ThreadDetailSnapshot {
        try await loadThreadDetail(threadID: threadID, machineID: nil)
    }
    func terminalAccess(environmentID: String) async throws -> TerminalAccess {
        throw GoatCoreError.coreBindingNotAttached(operation: "terminalAccess")
    }
    func openTerminal(threadID: String?, terminalID: String) async throws -> TerminalSnapshot {
        throw GoatCoreError.coreBindingNotAttached(operation: "openTerminal")
    }
    func resizeTerminal(sessionID: String, cols: Int, rows: Int) async throws -> TerminalSessionItem {
        throw GoatCoreError.coreBindingNotAttached(operation: "resizeTerminal")
    }
    func runTerminalProjectScript(threadID: String?, scriptID: String) async throws -> TerminalSnapshot {
        throw GoatCoreError.coreBindingNotAttached(operation: "runTerminalProjectScript")
    }


}

/// Honest production default used before `M1-INT` UniFFI + `M2-A` `GoatMobileKit` are linked into the app target.
/// Never fakes success: every operation throws `GoatCoreError.coreBindingNotAttached`.
public struct UnconfiguredGoatCoreClient: GoatCoreClientProtocol {
    public init() {}

    public func loadWorkspaceSnapshot() async throws -> WorkspaceSnapshot {
        throw GoatCoreError.coreBindingNotAttached(operation: "loadWorkspaceSnapshot")
    }

    public func selectMachine(id: String) async throws -> WorkspaceSnapshot {
        throw GoatCoreError.coreBindingNotAttached(operation: "selectMachine(\(id))")
    }

    public func reconnectMachine(id: String) async throws -> MachineSummary {
        throw GoatCoreError.coreBindingNotAttached(operation: "reconnectMachine(\(id))")
    }

    public func removeMachine(id: String) async throws -> WorkspaceSnapshot {
        throw GoatCoreError.coreBindingNotAttached(operation: "removeMachine(\(id))")
    }

    public func pairMachine(input: PairingMethodInput) async throws -> MachineSummary {
        throw GoatCoreError.coreBindingNotAttached(operation: "pairMachine")
    }

    public func launchBotPrompt(botID: String, prompt: String, modelID: String?) async throws -> ThreadSummary {
        throw GoatCoreError.coreBindingNotAttached(operation: "launchBotPrompt(\(botID))")
    }

    public func searchThreads(query: ThreadSearchQuery) async throws -> ThreadPageResult {
        throw GoatCoreError.coreBindingNotAttached(operation: "searchThreads")
    }

    public func setThreadPinned(threadID: String, isPinned: Bool) async throws -> ThreadSummary {
        throw GoatCoreError.coreBindingNotAttached(operation: "setThreadPinned(\(threadID))")
    }

    public func setThreadArchived(threadID: String, isArchived: Bool) async throws -> ThreadSummary {
        throw GoatCoreError.coreBindingNotAttached(operation: "setThreadArchived(\(threadID))")
    }

    public func resolveDecision(decisionID: String, action: InboxDecisionAction) async throws {
        throw GoatCoreError.coreBindingNotAttached(operation: "resolveDecision(\(decisionID), \(action.rawValue))")
    }

    public func answerDecision(decisionID: String, answer: String) async throws {
        throw GoatCoreError.coreBindingNotAttached(operation: "answerDecision(\(decisionID))")
    }

    public func snoozeInboxItem(itemID: String, durationLabel: String) async throws {
        throw GoatCoreError.coreBindingNotAttached(operation: "snoozeInboxItem(\(itemID))")
    }

    public func unsnoozeInboxItem(itemID: String) async throws {
        throw GoatCoreError.coreBindingNotAttached(operation: "unsnoozeInboxItem(\(itemID))")
    }

    public func markInboxItemRead(itemID: String) async throws {
        throw GoatCoreError.coreBindingNotAttached(operation: "markInboxItemRead(\(itemID))")
    }

    public func markAllInboxRead() async throws {
        throw GoatCoreError.coreBindingNotAttached(operation: "markAllInboxRead")
    }

    public func loadThreadDetail(threadID: String, machineID: String?) async throws -> ThreadDetailSnapshot {
        throw GoatCoreError.coreBindingNotAttached(operation: "loadThreadDetail(\(threadID))")
    }

    public func sendMessage(
        threadID: String,
        text: String,
        attachments: [ComposerAttachmentItem],
        configuration: ComposerConfiguration?
    ) async throws -> ThreadMessageItem {
        throw GoatCoreError.coreBindingNotAttached(operation: "sendMessage(\(threadID))")
    }

    public func stopThreadRun(threadID: String) async throws -> ThreadDetailSnapshot {
        throw GoatCoreError.coreBindingNotAttached(operation: "stopThreadRun(\(threadID))")
    }

    public func dispatchMessage(
        threadID: String,
        text: String,
        attachments: [ComposerAttachmentItem],
        configuration: ComposerConfiguration?,
        dispatchMode: ComposerDispatchMode
    ) async throws -> ComposerDispatchResult {
        throw GoatCoreError.coreBindingNotAttached(operation: "dispatchMessage(\(threadID))")
    }

    public func resumeThread(threadID: String) async throws -> ThreadDetailSnapshot {
        throw GoatCoreError.coreBindingNotAttached(operation: "resumeThread(\(threadID))")
    }

    public func startSideChat(threadID: String, prompt: String) async throws -> ThreadSummary {
        throw GoatCoreError.coreBindingNotAttached(operation: "startSideChat(\(threadID))")
    }

    public func updateComposerConfiguration(
        threadID: String,
        configuration: ComposerConfiguration
    ) async throws -> ComposerConfiguration {
        throw GoatCoreError.coreBindingNotAttached(operation: "updateComposerConfiguration(\(threadID))")
    }

    public func queueOutboxMessage(
        threadID: String,
        text: String,
        attachments: [ComposerAttachmentItem]
    ) async throws -> OutboxMessageEntry {
        throw GoatCoreError.coreBindingNotAttached(operation: "queueOutboxMessage(\(threadID))")
    }

    public func retryOutboxMessage(entryID: String) async throws -> ThreadMessageItem {
        throw GoatCoreError.coreBindingNotAttached(operation: "retryOutboxMessage(\(entryID))")
    }

    public func cancelOutboxMessage(entryID: String) async throws {
        throw GoatCoreError.coreBindingNotAttached(operation: "cancelOutboxMessage(\(entryID))")
    }

    public func loadLibrarySettings(identity: GoatAppIdentity) async throws -> LibrarySettingsSnapshot {
        throw GoatCoreError.coreBindingNotAttached(operation: "loadLibrarySettings")
    }

    public func updateNotificationPrivacy(_ mode: NotificationPrivacyMode) async throws -> NotificationPrivacyMode {
        throw GoatCoreError.coreBindingNotAttached(operation: "updateNotificationPrivacy")
    }

    public func updateAppearancePreference(_ preference: AppearancePreference) async throws -> AppearancePreference {
        throw GoatCoreError.coreBindingNotAttached(operation: "updateAppearancePreference")
    }

    public func clearVolatileCache() async throws -> StorageCacheBreakdown {
        throw GoatCoreError.coreBindingNotAttached(operation: "clearVolatileCache")
    }

    public func loadDiffSnapshot(threadID: String?, scope: DiffScope) async throws -> DiffSnapshot {
        throw GoatCoreError.coreBindingNotAttached(operation: "loadDiffSnapshot(\(scope.rawValue))")
    }

    public func loadDiffFile(threadID: String?, scope: DiffScope, path: String) async throws -> DiffFileDetail {
        throw GoatCoreError.coreBindingNotAttached(operation: "loadDiffFile(\(path))")
    }

    public func toggleDiffFileReviewed(threadID: String?, scope: DiffScope, path: String) async throws -> Bool {
        throw GoatCoreError.coreBindingNotAttached(operation: "toggleDiffFileReviewed(\(path))")
    }

    public func loadDiffReviewComments(threadID: String?, path: String) async throws -> [PrReviewCommentItem] {
        throw GoatCoreError.coreBindingNotAttached(operation: "loadDiffReviewComments(\(path))")
    }

    public func loadFilesSnapshot(threadID: String?, dirPath: String) async throws -> FilesSnapshot {
        throw GoatCoreError.coreBindingNotAttached(operation: "loadFilesSnapshot(\(dirPath))")
    }

    public func setDirectoryExpanded(threadID: String?, dirPath: String, expanded: Bool) async throws -> FilesSnapshot {
        throw GoatCoreError.coreBindingNotAttached(operation: "setDirectoryExpanded(\(dirPath))")
    }

    public func loadFilePreview(
        threadID: String?,
        path: String,
        startLine: Int,
        endLine: Int
    ) async throws -> FilePreviewResult {
        throw GoatCoreError.coreBindingNotAttached(operation: "loadFilePreview(\(path))")
    }

    public func searchFiles(threadID: String?, query: String, limit: Int) async throws -> [FileSearchMatchItem] {
        throw GoatCoreError.coreBindingNotAttached(operation: "searchFiles(\(query))")
    }

    public func invalidateFilePath(threadID: String?, path: String) async throws -> FilesSnapshot {
        throw GoatCoreError.coreBindingNotAttached(operation: "invalidateFilePath(\(path))")
    }

    public func loadTerminalSnapshot(threadID: String?) async throws -> TerminalSnapshot {
        throw GoatCoreError.coreBindingNotAttached(operation: "loadTerminalSnapshot")
    }

    public func selectTerminalSession(sessionID: String) async throws -> TerminalSnapshot {
        throw GoatCoreError.coreBindingNotAttached(operation: "selectTerminalSession(\(sessionID))")
    }

    public func createTerminalSession(
        threadID: String?,
        cwd: String?,
        title: String?
    ) async throws -> TerminalSessionItem {
        throw GoatCoreError.coreBindingNotAttached(operation: "createTerminalSession")
    }

    public func sendTerminalInput(sessionID: String, input: String) async throws -> TerminalSessionItem {
        throw GoatCoreError.coreBindingNotAttached(operation: "sendTerminalInput(\(sessionID))")
    }

    public func clearTerminalScrollback(sessionID: String) async throws -> TerminalSessionItem {
        throw GoatCoreError.coreBindingNotAttached(operation: "clearTerminalScrollback(\(sessionID))")
    }

    public func reconnectTerminalSession(sessionID: String) async throws -> TerminalSessionItem {
        throw GoatCoreError.coreBindingNotAttached(operation: "reconnectTerminalSession(\(sessionID))")
    }

    public func closeTerminalSession(sessionID: String) async throws -> TerminalSnapshot {
        throw GoatCoreError.coreBindingNotAttached(operation: "closeTerminalSession(\(sessionID))")
    }

    public func loadPullRequests(filter: PrFilter) async throws -> PrSnapshot {
        throw GoatCoreError.coreBindingNotAttached(operation: "loadPullRequests")
    }

    public func loadPullRequestDetail(prID: String) async throws -> PrDetailItem {
        throw GoatCoreError.coreBindingNotAttached(operation: "loadPullRequestDetail(\(prID))")
    }

    public func setPullRequestWatched(prID: String, watched: Bool) async throws -> PrSummaryItem {
        throw GoatCoreError.coreBindingNotAttached(operation: "setPullRequestWatched(\(prID))")
    }

    public func performPullRequestAction(prID: String, action: PrActionKind) async throws -> PrDetailItem {
        throw GoatCoreError.coreBindingNotAttached(operation: "performPullRequestAction(\(prID))")
    }
}
