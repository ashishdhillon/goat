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
