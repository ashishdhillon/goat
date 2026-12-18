import Foundation

/// Honest error surfaced by M4-B parity surfaces in Release builds until a live host transport
/// is attached or startup cutover completes. Never fabricates preview fixtures outside `#if DEBUG`.
public enum UnconfiguredM4BError: LocalizedError, Sendable, Equatable {
    case coreBindingNotAttached(domain: String)
    case cutoverBlocked(reason: String)

    public var errorDescription: String? {
        switch self {
        case .coreBindingNotAttached(let domain):
            return "\(domain) requires an active GOAT 2 host connection."
        case .cutoverBlocked(let reason):
            return reason
        }
    }
}

private func checkM4BCutoverGate(_ gate: BootstrapCutoverGate?, domain: String) async throws {
    guard let gate else { return }
    let state = await gate.currentState()
    if !state.allowsClientStartup {
        throw UnconfiguredM4BError.cutoverBlocked(
            reason: "Secure credential migration must complete before opening \(domain)."
        )
    }
}

public struct UnconfiguredGitWriteClient: GitWriteClientProtocol {
    private let cutoverGate: BootstrapCutoverGate?
    public init(cutoverGate: BootstrapCutoverGate? = nil) { self.cutoverGate = cutoverGate }

    private func fail() async throws -> Never {
        try await checkM4BCutoverGate(cutoverGate, domain: "Git Write")
        throw UnconfiguredM4BError.coreBindingNotAttached(domain: "Git Write")
    }

    public func loadSnapshot() async throws -> GitRepoSnapshot { try await fail() }
    public func stage(paths: [String]) async throws -> GitRepoSnapshot { try await fail() }
    public func unstage(paths: [String]) async throws -> GitRepoSnapshot { try await fail() }
    public func commit(draft: GitCommitDraft) async throws -> GitRepoSnapshot { try await fail() }
    public func checkoutBranch(name: String) async throws -> GitRepoSnapshot { try await fail() }
    public func createBranch(name: String, baseRef: String?, checkout: Bool) async throws -> GitRepoSnapshot { try await fail() }
    public func switchWorktree(path: String) async throws -> GitRepoSnapshot { try await fail() }
    public func createWorktree(branch: String, worktreePath: String, baseRef: String?) async throws -> GitRepoSnapshot { try await fail() }
    public func requestConfirmation(action: GitWriteAction, targets: [String], nowMs: UInt64) async throws -> GitConfirmationChallenge { try await fail() }
    public func discardChanges(paths: [String], confirmationToken: String?, nowMs: UInt64) async throws -> GitRepoSnapshot { try await fail() }
    public func stash(message: String?, includeUntracked: Bool, confirmationToken: String?, nowMs: UInt64) async throws -> GitRepoSnapshot { try await fail() }
}

public struct UnconfiguredNotesClient: NotesClientProtocol {
    private let cutoverGate: BootstrapCutoverGate?
    public init(cutoverGate: BootstrapCutoverGate? = nil) { self.cutoverGate = cutoverGate }

    private func fail() async throws -> Never {
        try await checkM4BCutoverGate(cutoverGate, domain: "Notes")
        throw UnconfiguredM4BError.coreBindingNotAttached(domain: "Notes")
    }

    public func loadCatalog() async throws -> [NoteRecord] { try await fail() }
    public func createNote(kind: NoteItemKind, title: String, body: String, tags: [String], nowMs: UInt64) async throws -> NoteRecord { try await fail() }
    public func saveNote(noteId: String, expectedVersion: UInt64, title: String, body: String, tags: [String], nowMs: UInt64) async throws -> NoteRecord { try await fail() }
    public func upsertRemoteNote(_ record: NoteRecord) async throws -> NoteRecord { try await fail() }
    public func resolveConflict(noteId: String, strategy: NoteConflictResolution, localTitle: String, localBody: String, localTags: [String], nowMs: UInt64) async throws -> NoteConflictOutcome { try await fail() }
    public func deleteNote(noteId: String) async throws { try await fail() }
}

public struct UnconfiguredMemoryClient: MemoryClientProtocol {
    private let cutoverGate: BootstrapCutoverGate?
    public init(cutoverGate: BootstrapCutoverGate? = nil) { self.cutoverGate = cutoverGate }

    private func fail() async throws -> Never {
        try await checkM4BCutoverGate(cutoverGate, domain: "Memory")
        throw UnconfiguredM4BError.coreBindingNotAttached(domain: "Memory")
    }

    public func loadSnapshot() async throws -> MemorySnapshot { try await fail() }
    public func queueEdit(entryId: String, expectedRevision: String, title: String, content: String, tags: [String], nowMs: UInt64) async throws -> PendingMemoryMutation { try await fail() }
    public func queueDelete(entryId: String, expectedRevision: String, reason: String?, nowMs: UInt64) async throws -> PendingMemoryMutation { try await fail() }
    public func cancelMutation(mutationId: String) async throws { try await fail() }
    public func commitMutation(mutationId: String, nowMs: UInt64) async throws -> MemorySnapshot { try await fail() }
    public func setIncompleteScan(_ incomplete: Bool, reason: String?) async {}
}

public struct UnconfiguredMediaStudioClient: MediaStudioClientProtocol {
    private let cutoverGate: BootstrapCutoverGate?
    public init(cutoverGate: BootstrapCutoverGate? = nil) { self.cutoverGate = cutoverGate }

    private func fail() async throws -> Never {
        try await checkM4BCutoverGate(cutoverGate, domain: "Media Studio")
        throw UnconfiguredM4BError.coreBindingNotAttached(domain: "Media Studio")
    }

    public func loadSnapshot(filter: MediaGalleryFilter) async throws -> MediaStudioSnapshot { try await fail() }
    public func enqueueGenerationJob(provider: String, modelId: String, kind: MediaAssetKind, aspectRatio: String, prompt: String, nowMs: UInt64) async throws -> MediaGenerationJob { try await fail() }
    public func updateJobProgress(jobId: String, nextStatus: MediaJobStatus, progressPercent: Int, outputAssetId: String?, errorMessage: String?, nowMs: UInt64) async throws -> MediaGenerationJob { try await fail() }
    public func exportAsset(assetId: String, destination: String) async throws -> MediaAsset { try await fail() }
    public func deleteAsset(assetId: String) async throws -> MediaDeletePlan { try await fail() }
    public func previewCacheStats() async throws -> MediaPreviewCacheStats { try await fail() }
}

public struct UnconfiguredLiveViewClient: LiveViewClientProtocol {
    private let cutoverGate: BootstrapCutoverGate?
    public init(cutoverGate: BootstrapCutoverGate? = nil) { self.cutoverGate = cutoverGate }

    private func fail() async throws -> Never {
        try await checkM4BCutoverGate(cutoverGate, domain: "Live View")
        throw UnconfiguredM4BError.coreBindingNotAttached(domain: "Live View")
    }

    public func listSessions() async throws -> [LiveViewSession] { try await fail() }
    public func openSession(sessionId: String, targetKind: LiveViewTargetKind, targetId: String, accessMode: LiveViewAccessMode) async throws -> LiveViewSession { try await fail() }
    public func setSessionStatus(sessionId: String, status: LiveViewSessionStatus) async throws -> LiveViewSession { try await fail() }
    public func setAccessMode(sessionId: String, mode: LiveViewAccessMode) async throws -> LiveViewSession { try await fail() }
    public func setPrivacyCurtain(sessionId: String, state: PrivacyCurtainState) async throws -> LiveViewSession { try await fail() }
    public func ingestFrameTelemetry(sessionId: String, frame: LiveViewFrameTelemetryInput) async throws -> LiveViewSession { try await fail() }
    public func acquireControl(sessionId: String, nowMs: UInt64, ttlMs: UInt64) async throws -> LiveViewSession { try await fail() }
    public func releaseControl(sessionId: String) async throws -> LiveViewSession { try await fail() }
    public func dispatchInput(sessionId: String, action: LiveViewInputAction, nowMs: UInt64) async throws -> ValidatedLiveViewInput { try await fail() }
    public func emergencyStop(sessionId: String) async throws -> LiveViewSession { try await fail() }
}

public extension M4BParityClients {
    /// Honest Release default returning fail-closed unconfigured clients gated behind startup cutover.
    static func unconfigured(cutoverGate: BootstrapCutoverGate? = nil) -> M4BParityClients {
        M4BParityClients(
            gitWrite: UnconfiguredGitWriteClient(cutoverGate: cutoverGate),
            notes: UnconfiguredNotesClient(cutoverGate: cutoverGate),
            memory: UnconfiguredMemoryClient(cutoverGate: cutoverGate),
            mediaStudio: UnconfiguredMediaStudioClient(cutoverGate: cutoverGate),
            liveView: UnconfiguredLiveViewClient(cutoverGate: cutoverGate)
        )
    }
}
