import Foundation

/// Explicit cross-platform startup cutover state mirroring Android `GoatNativeApplication.kt`
/// and M1-C `MigrationPhase`.
public enum CutoverMigrationState: Sendable, Equatable {
    case pending
    case running
    case noLegacyData
    case completed(KeychainCutoverReport)
    case incomplete(KeychainCutoverReport)
    case failed(String)

    public var allowsClientStartup: Bool {
        switch self {
        case .noLegacyData, .completed:
            return true
        case .pending, .running, .incomplete, .failed:
            return false
        }
    }

    public init(from state: KeychainCutoverMigrationState) {
        switch state {
        case .idle:
            self = .pending
        case .migrating:
            self = .running
        case .waitingForDeviceUnlock:
            self = .incomplete(
                KeychainCutoverReport(
                    migratedKeys: [],
                    preservedExistingNativeKeys: [],
                    postponedKeys: [],
                    skippedNotPresentCount: 0,
                    protectedDataReady: false
                )
            )
        case .completed(let report):
            self = report.isCleanInstall ? .noLegacyData : .completed(report)
        case .postponed(let report):
            self = .incomplete(report)
        case .failed(let message):
            self = .failed(message)
        }
    }
}

/// Shared, serialized startup & retry cutover gate owned by `GoatAppBootstrap` and consumed by
/// `GoatAppRootView` and `WorkspaceViewModel` so startup never bypasses cutover or forks state.
public actor BootstrapCutoverGate {
    public nonisolated let migrator: LegacyExpoSecureStoreMigrator
    private var state: CutoverMigrationState = .pending
    private var uiState: KeychainCutoverMigrationState = .idle

    public init(migrator: LegacyExpoSecureStoreMigrator) {
        self.migrator = migrator
    }

    public func currentState() -> CutoverMigrationState {
        state
    }

    public func currentUIState() -> KeychainCutoverMigrationState {
        uiState
    }

    public func awaitMigration(waitForUnlock: Bool) async -> (bootstrapState: CutoverMigrationState, uiState: KeychainCutoverMigrationState) {
        switch state {
        case .noLegacyData, .completed:
            return (state, uiState)
        case .pending, .running, .incomplete, .failed:
            state = .running
            uiState = .migrating
            let outcome = await migrator.runMigration(waitForUnlock: waitForUnlock)
            let mapped = CutoverMigrationState(from: outcome)
            state = mapped
            uiState = outcome
            return (mapped, outcome)
        }
    }
}

/// Runtime bootstrap container wiring `GoatAppIdentity` (including explicit `penChannel`),
/// `ProtectedDataGate`, `LegacyExpoSecureStoreReader`, `LegacyExpoSecureStoreMigrator`,
/// shared `BootstrapCutoverGate`, and `GoatSuspensionDriver`.
public final class GoatAppBootstrap: @unchecked Sendable {
    public let identity: GoatAppIdentity
    public let protectedDataGate: ProtectedDataGate
    public let legacySecureStoreReader: LegacyExpoSecureStoreReader
    public let legacySecureStoreMigrator: LegacyExpoSecureStoreMigrator
    public let cutoverGate: BootstrapCutoverGate
    public let suspensionCoordinator: SerialSuspensionCoordinator
    public let suspensionDriver: GoatSuspensionDriver
    private let defaultClientLock = NSLock()
    private var memoizedDefaultCoreClient: (any GoatCoreClientProtocol)?

    public init(
        identity: GoatAppIdentity = .current(),
        protectedDataGate: ProtectedDataGate,
        taskRunner: any SuspensionBackgroundTaskRunner,
        keychainBackend: any KeychainStorageBackend = SecurityFrameworkKeychainBackend(),
        localCatalogMetadataProvider: (any LocalCatalogMetadataProvider)? = nil,
        suspensionCoordinator: SerialSuspensionCoordinator = SerialSuspensionCoordinator()
    ) {
        self.identity = identity
        self.protectedDataGate = protectedDataGate
        let reader = LegacyExpoSecureStoreReader(
            accessGroup: identity.keychainAccessGroup,
            backend: keychainBackend,
            protectedDataGate: protectedDataGate
        )
        self.legacySecureStoreReader = reader
        let migrator = LegacyExpoSecureStoreMigrator(
            reader: reader,
            protectedDataGate: protectedDataGate,
            localCatalogMetadataProvider: localCatalogMetadataProvider
                ?? SQLiteHotShellCatalogMetadataProvider()
        )
        self.legacySecureStoreMigrator = migrator
        self.cutoverGate = BootstrapCutoverGate(migrator: migrator)
        self.suspensionCoordinator = suspensionCoordinator
        self.suspensionDriver = GoatSuspensionDriver(
            target: suspensionCoordinator,
            taskRunner: taskRunner
        )
    }

    /// Current startup cutover migration state (`pending`, `running`, `noLegacyData`, `completed`, `incomplete`, `failed`).
    public func currentCutoverMigrationState() async -> CutoverMigrationState {
        await cutoverGate.currentState()
    }

    /// Startup gate awaiting serialized legacy Keychain cutover migration before initializing native clients.
    @discardableResult
    public func awaitCutoverMigration(waitForUnlock: Bool = true) async -> CutoverMigrationState {
        await cutoverGate.awaitMigration(waitForUnlock: waitForUnlock).bootstrapState
    }

    /// Registers a SQLite / native file-holding participant (e.g. Rust `NativeClientHandle`) for `0xdead10cc` quiesce.
    @discardableResult
    public func registerSuspensionParticipant(_ participant: any SuspensionQuiesceParticipant) -> Bool {
        suspensionCoordinator.register(participant)
    }

    /// Returns the memoized `GoatCoreClientProtocol` for app launch (safe to call from SwiftUI
    /// `App.body` without ever leaking duplicate SQLite handles or suspension participants).
    ///
    /// Live SQLite opening (`conversations.sqlite` + `shell-store.sqlite`) is deferred until the
    /// first post-cutover operation so startup Keychain/SQLite cutover migration finishes BEFORE
    /// `NativeClientHandle` touches disk.
    public func makeDefaultCoreClient(
        processArguments: [String] = ProcessInfo.processInfo.arguments
    ) -> any GoatCoreClientProtocol {
        defaultClientLock.lock()
        defer { defaultClientLock.unlock() }
        if let existing = memoizedDefaultCoreClient {
            return existing
        }
        #if DEBUG
        if processArguments.contains("-goat-preview-demo") {
            let preview = PreviewGoatCoreClient()
            memoizedDefaultCoreClient = preview
            return preview
        }
        #endif
        let deferred = DeferredLiveGoatCoreClient(bootstrap: self)
        memoizedDefaultCoreClient = deferred
        return deferred
    }

    /// Lazily constructs and registers the real `LiveGoatCoreClient` once cutover has settled.
    fileprivate func openLiveClientPostCutover() -> any GoatCoreClientProtocol {
        if let bridge = try? GoatNativeClientRuntime.makeDefaultBridge(),
           let liveClient = try? LiveGoatCoreClient(bridge: bridge, identity: identity) {
            _ = registerSuspensionParticipant(liveClient.makeSuspensionParticipant())
            return liveClient
        }
        return UnconfiguredGoatCoreClient()
    }
}

/// Memoized, cutover-safe wrapper that defers opening `NativeClientHandle` (and its dual SQLite
/// databases) off the main thread until the first post-cutover client call arrives.
private final class DeferredLiveGoatCoreClient: GoatCoreClientProtocol, FfiMetricsProvider, @unchecked Sendable {
    private weak var bootstrap: GoatAppBootstrap?
    private let lock = NSLock()
    private var resolvedClient: (any GoatCoreClientProtocol)?

    init(bootstrap: GoatAppBootstrap) {
        self.bootstrap = bootstrap
    }

    private func resolve() -> any GoatCoreClientProtocol {
        lock.withLock {
            if let existing = resolvedClient {
                return existing
            }
            let opened = bootstrap?.openLiveClientPostCutover() ?? UnconfiguredGoatCoreClient()
            resolvedClient = opened
            return opened
        }
    }

    func currentFfiMetrics() -> FfiBoundaryMetricsSnapshot {
        let existing = lock.withLock { resolvedClient }
        if let provider = existing as? any FfiMetricsProvider {
            return provider.currentFfiMetrics()
        }
        return FfiBoundaryMetricsSnapshot()
    }

    func loadWorkspaceSnapshot() async throws -> WorkspaceSnapshot {
        try await resolve().loadWorkspaceSnapshot()
    }
    func selectMachine(id: String) async throws -> WorkspaceSnapshot {
        try await resolve().selectMachine(id: id)
    }
    func reconnectMachine(id: String) async throws -> MachineSummary {
        try await resolve().reconnectMachine(id: id)
    }
    func removeMachine(id: String) async throws -> WorkspaceSnapshot {
        try await resolve().removeMachine(id: id)
    }
    func pairMachine(input: PairingMethodInput) async throws -> MachineSummary {
        try await resolve().pairMachine(input: input)
    }
    func launchBotPrompt(botID: String, prompt: String, modelID: String?) async throws -> ThreadSummary {
        try await resolve().launchBotPrompt(botID: botID, prompt: prompt, modelID: modelID)
    }
    func searchThreads(query: ThreadSearchQuery) async throws -> ThreadPageResult {
        try await resolve().searchThreads(query: query)
    }
    func setThreadPinned(threadID: String, isPinned: Bool) async throws -> ThreadSummary {
        try await resolve().setThreadPinned(threadID: threadID, isPinned: isPinned)
    }
    func setThreadArchived(threadID: String, isArchived: Bool) async throws -> ThreadSummary {
        try await resolve().setThreadArchived(threadID: threadID, isArchived: isArchived)
    }
    func resolveDecision(decisionID: String, action: InboxDecisionAction) async throws {
        try await resolve().resolveDecision(decisionID: decisionID, action: action)
    }
    func answerDecision(decisionID: String, answer: String) async throws {
        try await resolve().answerDecision(decisionID: decisionID, answer: answer)
    }
    func snoozeInboxItem(itemID: String, durationLabel: String) async throws {
        try await resolve().snoozeInboxItem(itemID: itemID, durationLabel: durationLabel)
    }
    func unsnoozeInboxItem(itemID: String) async throws {
        try await resolve().unsnoozeInboxItem(itemID: itemID)
    }
    func markInboxItemRead(itemID: String) async throws {
        try await resolve().markInboxItemRead(itemID: itemID)
    }
    func markAllInboxRead() async throws {
        try await resolve().markAllInboxRead()
    }
    func loadThreadDetail(threadID: String, machineID: String?) async throws -> ThreadDetailSnapshot {
        try await resolve().loadThreadDetail(threadID: threadID, machineID: machineID)
    }
    func sendMessage(threadID: String, text: String, attachments: [ComposerAttachmentItem], configuration: ComposerConfiguration?) async throws -> ThreadMessageItem {
        try await resolve().sendMessage(threadID: threadID, text: text, attachments: attachments, configuration: configuration)
    }
    func stopThreadRun(threadID: String) async throws -> ThreadDetailSnapshot {
        try await resolve().stopThreadRun(threadID: threadID)
    }
    func updateComposerConfiguration(threadID: String, configuration: ComposerConfiguration) async throws -> ComposerConfiguration {
        try await resolve().updateComposerConfiguration(threadID: threadID, configuration: configuration)
    }
    func queueOutboxMessage(threadID: String, text: String, attachments: [ComposerAttachmentItem]) async throws -> OutboxMessageEntry {
        try await resolve().queueOutboxMessage(threadID: threadID, text: text, attachments: attachments)
    }
    func retryOutboxMessage(entryID: String) async throws -> ThreadMessageItem {
        try await resolve().retryOutboxMessage(entryID: entryID)
    }
    func cancelOutboxMessage(entryID: String) async throws {
        try await resolve().cancelOutboxMessage(entryID: entryID)
    }
    func loadLibrarySettings(identity: GoatAppIdentity) async throws -> LibrarySettingsSnapshot {
        try await resolve().loadLibrarySettings(identity: identity)
    }
    func updateNotificationPrivacy(_ mode: NotificationPrivacyMode) async throws -> NotificationPrivacyMode {
        try await resolve().updateNotificationPrivacy(mode)
    }
    func updateAppearancePreference(_ preference: AppearancePreference) async throws -> AppearancePreference {
        try await resolve().updateAppearancePreference(preference)
    }
    func clearVolatileCache() async throws -> StorageCacheBreakdown {
        try await resolve().clearVolatileCache()
    }
    func loadDiffSnapshot(threadID: String?, scope: DiffScope) async throws -> DiffSnapshot {
        try await resolve().loadDiffSnapshot(threadID: threadID, scope: scope)
    }
    func loadDiffFile(threadID: String?, scope: DiffScope, path: String) async throws -> DiffFileDetail {
        try await resolve().loadDiffFile(threadID: threadID, scope: scope, path: path)
    }
    func toggleDiffFileReviewed(threadID: String?, scope: DiffScope, path: String) async throws -> Bool {
        try await resolve().toggleDiffFileReviewed(threadID: threadID, scope: scope, path: path)
    }
    func loadDiffReviewComments(threadID: String?, path: String) async throws -> [PrReviewCommentItem] {
        try await resolve().loadDiffReviewComments(threadID: threadID, path: path)
    }
    func loadFilesSnapshot(threadID: String?, dirPath: String) async throws -> FilesSnapshot {
        try await resolve().loadFilesSnapshot(threadID: threadID, dirPath: dirPath)
    }
    func setDirectoryExpanded(threadID: String?, dirPath: String, expanded: Bool) async throws -> FilesSnapshot {
        try await resolve().setDirectoryExpanded(threadID: threadID, dirPath: dirPath, expanded: expanded)
    }
    func loadFilePreview(threadID: String?, path: String, startLine: Int, endLine: Int) async throws -> FilePreviewResult {
        try await resolve().loadFilePreview(threadID: threadID, path: path, startLine: startLine, endLine: endLine)
    }
    func searchFiles(threadID: String?, query: String, limit: Int) async throws -> [FileSearchMatchItem] {
        try await resolve().searchFiles(threadID: threadID, query: query, limit: limit)
    }
    func invalidateFilePath(threadID: String?, path: String) async throws -> FilesSnapshot {
        try await resolve().invalidateFilePath(threadID: threadID, path: path)
    }
    func loadTerminalSnapshot(threadID: String?) async throws -> TerminalSnapshot {
        try await resolve().loadTerminalSnapshot(threadID: threadID)
    }
    func selectTerminalSession(sessionID: String) async throws -> TerminalSnapshot {
        try await resolve().selectTerminalSession(sessionID: sessionID)
    }
    func createTerminalSession(threadID: String?, cwd: String?, title: String?) async throws -> TerminalSessionItem {
        try await resolve().createTerminalSession(threadID: threadID, cwd: cwd, title: title)
    }
    func sendTerminalInput(sessionID: String, input: String) async throws -> TerminalSessionItem {
        try await resolve().sendTerminalInput(sessionID: sessionID, input: input)
    }
    func clearTerminalScrollback(sessionID: String) async throws -> TerminalSessionItem {
        try await resolve().clearTerminalScrollback(sessionID: sessionID)
    }
    func reconnectTerminalSession(sessionID: String) async throws -> TerminalSessionItem {
        try await resolve().reconnectTerminalSession(sessionID: sessionID)
    }
    func closeTerminalSession(sessionID: String) async throws -> TerminalSnapshot {
        try await resolve().closeTerminalSession(sessionID: sessionID)
    }
    func loadPullRequests(filter: PrFilter) async throws -> PrSnapshot {
        try await resolve().loadPullRequests(filter: filter)
    }
    func loadPullRequestDetail(prID: String) async throws -> PrDetailItem {
        try await resolve().loadPullRequestDetail(prID: prID)
    }
    func setPullRequestWatched(prID: String, watched: Bool) async throws -> PrSummaryItem {
        try await resolve().setPullRequestWatched(prID: prID, watched: watched)
    }
    func performPullRequestAction(prID: String, action: PrActionKind) async throws -> PrDetailItem {
        try await resolve().performPullRequestAction(prID: prID, action: action)
    }
}
