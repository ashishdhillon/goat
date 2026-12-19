import Foundation

/// Load lifecycle state for Media Studio (`mediaStudioStore.ts:60` + fail-closed `.notAttached`).
public enum MediaStudioLoadStatus: Sendable, Equatable {
    case idle
    case loading
    case ready
    case error
    case notAttached
}

/// Capabilities fetch status (`capabilitiesStore.ts:9`).
public enum MediaCapabilitiesStatus: Sendable, Equatable {
    case idle
    case loading
    case ready
    case error
}

/// One in-flight or failed generation tile (`mediaStudioStore.ts:46-55`).
public struct MediaPendingJob: Identifiable, Sendable, Equatable {
    public enum Status: Sendable, Equatable {
        case running
        case failed
    }

    public let id: String
    public let kind: MediaKind
    public let request: MediaGenerateRequest
    public let prompt: String
    public let aspectRatio: String?
    public let startedAtMs: Int64
    public var status: Status
    public var error: String?

    public init(
        id: String,
        kind: MediaKind,
        request: MediaGenerateRequest,
        prompt: String,
        aspectRatio: String?,
        startedAtMs: Int64,
        status: Status = .running,
        error: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.request = request
        self.prompt = prompt
        self.aspectRatio = aspectRatio
        self.startedAtMs = startedAtMs
        self.status = status
        self.error = error
    }

    public func elapsedSeconds(nowMs: Int64) -> Int {
        max(0, Int((nowMs - startedAtMs) / 1000))
    }
}

/// Per-environment session cache preserving Media Studio drafts, library items, and pending/failed jobs
/// across screen navigation, matching RN `useMobileMediaStudio.ts:29-59` and `events.ts:4-17`.
@MainActor
public final class MediaStudioSessionCache {
    public static let shared = MediaStudioSessionCache()

    private var entries: [String: MediaStudioViewModel] = [:]

    public init() {}

    /// Returns the existing per-environment `MediaStudioViewModel` (re-attaching `client` so a fresh
    /// transport handle is used without losing drafts or in-flight jobs), or creates and caches one.
    public func viewModel(
        for environmentId: String,
        client: any MediaStudioClientProtocol
    ) -> MediaStudioViewModel {
        let key = environmentId.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = entries[key] {
            existing.attachClient(client)
            return existing
        }
        let created = MediaStudioViewModel(environmentId: environmentId, client: client)
        entries[key] = created
        return created
    }

    /// Updates a per-environment draft before navigating (mirrors RN `openMobileMediaStudio` in `events.ts:19-25`).
    public func updateDraft(
        for environmentId: String,
        client: any MediaStudioClientProtocol,
        _ transform: (MediaStudioDraft) -> MediaStudioDraft
    ) {
        let vm = viewModel(for: environmentId, client: client)
        vm.draft = transform(vm.draft)
    }

    public func remove(environmentId: String) {
        let key = environmentId.trimmingCharacters(in: .whitespacesAndNewlines)
        entries.removeValue(forKey: key)?.dispose()
    }

    public func clearAll() {
        for vm in entries.values { vm.dispose() }
        entries.removeAll()
    }
}

public extension MediaStudioViewModel {
    // MARK: - Providers Sheet Mutations

    func toggleProvider(_ provider: String, enabled: Bool) async {
        busyProviderId = provider
        providerErrorMessage = nil
        let activeBefore = resolvedModel
        do {
            let updated = try await client.setMediaProviderEnabled(
                environmentId: environmentId,
                provider: provider,
                enabled: enabled
            )
            guard !disposed else { return }
            capabilities = updated
            capabilitiesStatus = .ready
            if !enabled, let activeBefore, activeBefore.provider == provider, draft.modelId == nil {
                // Pin disabled route so resolution returns nil ("Choose model") instead of silently switching.
                draft.provider = activeBefore.provider
                draft.modelId = activeBefore.modelId
            }
        } catch {
            providerErrorMessage = MediaStudioLogic.sanitizeError(
                error.localizedDescription,
                fallback: "Could not update provider"
            )
        }
        busyProviderId = nil
    }

    func saveProviderKey(_ provider: String, apiKey: String) async -> Bool {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        busyProviderId = provider
        providerErrorMessage = nil
        var succeeded = false
        do {
            let updated = try await client.saveMediaProviderKey(
                environmentId: environmentId,
                provider: provider,
                apiKey: trimmed
            )
            guard !disposed else { return false }
            capabilities = updated
            capabilitiesStatus = .ready
            succeeded = true
        } catch {
            providerErrorMessage = MediaStudioLogic.sanitizeError(
                error.localizedDescription,
                fallback: "Could not save API key"
            )
        }
        busyProviderId = nil
        return succeeded
    }

    func deleteProviderKey(_ provider: String) async {
        busyProviderId = provider
        providerErrorMessage = nil
        let activeBefore = resolvedModel
        do {
            let updated = try await client.deleteMediaProviderKey(
                environmentId: environmentId,
                provider: provider
            )
            guard !disposed else { return }
            capabilities = updated
            capabilitiesStatus = .ready
            if let activeBefore, activeBefore.provider == provider, draft.modelId == nil {
                draft.provider = activeBefore.provider
                draft.modelId = activeBefore.modelId
            }
        } catch {
            providerErrorMessage = MediaStudioLogic.sanitizeError(
                error.localizedDescription,
                fallback: "Could not remove API key"
            )
        }
        busyProviderId = nil
    }
}
