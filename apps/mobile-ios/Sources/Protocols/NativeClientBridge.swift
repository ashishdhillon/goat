import Foundation

/// Lock-free atomic FFI boundary telemetry snapshot matching `crates/goat2-client-ffi` `FfiBoundaryMetrics`.
public struct FfiBoundaryMetricsSnapshot: Sendable, Equatable, Codable {
    public let rustInternalEventsTotal: UInt64
    public let ffiCallsTotal: UInt64
    public let ffiBytesOutTotal: UInt64
    public let wakeSignalsTotal: UInt64
    public let coalescedBatchesTotal: UInt64
    public let offscreenSuppressedEventsTotal: UInt64

    public init(
        rustInternalEventsTotal: UInt64 = 0,
        ffiCallsTotal: UInt64 = 0,
        ffiBytesOutTotal: UInt64 = 0,
        wakeSignalsTotal: UInt64 = 0,
        coalescedBatchesTotal: UInt64 = 0,
        offscreenSuppressedEventsTotal: UInt64 = 0
    ) {
        self.rustInternalEventsTotal = rustInternalEventsTotal
        self.ffiCallsTotal = ffiCallsTotal
        self.ffiBytesOutTotal = ffiBytesOutTotal
        self.wakeSignalsTotal = wakeSignalsTotal
        self.coalescedBatchesTotal = coalescedBatchesTotal
        self.offscreenSuppressedEventsTotal = offscreenSuppressedEventsTotal
    }

    /// Ratio of internal Rust pipeline events absorbed per FFI call (proves zero-ping-pong batching).
    public var eventsPerFfiCallLabel: String {
        guard ffiCallsTotal > 0 else { return "0.0x" }
        let ratio = Double(rustInternalEventsTotal) / Double(ffiCallsTotal)
        return String(format: "%.1fx", ratio)
    }
}

/// Provider seam allowing M4-C Diagnostics to read live lock-free `FfiBoundaryMetricsSnapshot`.
public protocol FfiMetricsProvider: Sendable {
    func currentFfiMetrics() -> FfiBoundaryMetricsSnapshot
}

/// Canonical active UI surface matching `crates/goat2-client-ffi` `FfiClientSurface`.
public enum NativeClientSurface: Sendable, Equatable {
    case workspace
    case thread(environmentID: String, threadID: String)
    case bot(environmentID: String, botID: String)
    case terminal(environmentID: String, threadID: String, sessionID: String)
    case review(environmentID: String, threadID: String)
    case background
}

/// Canonical host RPC specification matching `crates/goat2-client-ffi` `FfiRpcRequestSpec`.
public struct NativeRpcRequestSpec: Sendable, Equatable {
    public let environmentID: String
    public let method: String
    public let paramsJSON: String
    public let timeoutMs: UInt64?

    public init(
        environmentID: String,
        method: String,
        paramsJSON: String = "{}",
        timeoutMs: UInt64? = 15_000
    ) {
        self.environmentID = environmentID
        self.method = method
        self.paramsJSON = paramsJSON
        self.timeoutMs = timeoutMs
    }
}

/// Outbound RPC frame returned by `NativeClientHandle.send_rpc_request`.
public struct NativeRpcOutboundFrame: Sendable, Equatable {
    public let environmentID: String
    public let socketID: String
    public let attachmentEpoch: UInt64
    public let requestID: String?
    public let clientRequestID: String?
    public let subscriptionID: String?
    public let payloadJSON: String

    public init(
        environmentID: String,
        socketID: String,
        attachmentEpoch: UInt64,
        requestID: String?,
        clientRequestID: String? = nil,
        subscriptionID: String? = nil,
        payloadJSON: String
    ) {
        self.environmentID = environmentID
        self.socketID = socketID
        self.attachmentEpoch = attachmentEpoch
        self.requestID = requestID
        self.clientRequestID = clientRequestID
        self.subscriptionID = subscriptionID
        self.payloadJSON = payloadJSON
    }
}

/// Unified pull-drain change emitted across FFI matching `FfiNativeClientChange`.
public enum NativeClientChangeEvent: Sendable, Equatable {
    case visibleThreadDelta(
        environmentID: String,
        threadID: String,
        itemID: String,
        offsetUtf16: UInt64,
        text: String,
        isFinal: Bool,
        revision: UInt64
    )
    case inboxSummaryUpdated(
        needsYouCount: UInt32,
        runningCount: UInt32,
        unreadDoneCount: UInt32,
        totalUnreadCount: UInt32,
        revision: UInt64
    )
    case workspaceInvalidated(environmentID: String, revision: UInt64)
    case socketStateChanged(
        environmentID: String,
        socketID: String,
        connected: Bool,
        attachmentEpoch: UInt64,
        closeCode: UInt16?,
        revision: UInt64
    )
    case rpcResponseReceived(
        environmentID: String,
        requestID: String,
        method: String,
        ok: Bool,
        resultJSON: String?,
        errorCode: Int64?,
        revision: UInt64
    )
    case rpcProgressReceived(
        environmentID: String,
        requestID: String,
        method: String,
        frameType: String,
        revision: UInt64
    )
    case outboxDelivered(clientRequestID: String, revision: UInt64)
    case resyncRequested(subID: String, threadID: String, itemID: String, revision: UInt64)
}

/// Byte-budgeted change batch returned by `drainChanges(byteBudget:)`.
public struct NativeChangeBatch: Sendable, Equatable {
    public let revision: UInt64
    public let changes: [NativeClientChangeEvent]
    public let hasMore: Bool
    public let approxBytes: UInt64

    public init(revision: UInt64, changes: [NativeClientChangeEvent], hasMore: Bool, approxBytes: UInt64) {
        self.revision = revision
        self.changes = changes
        self.hasMore = hasMore
        self.approxBytes = approxBytes
    }
}

/// Dual-SQLite `0xdead10cc` quiesce report matching `FfiNativeQuiesceReport`.
public struct NativeQuiesceReport: Sendable, Equatable {
    public let totalOpenConnectionsAfter: UInt32
    public let totalActiveTransactionsAfter: UInt32
    public let safeToSuspend: Bool

    public init(
        totalOpenConnectionsAfter: UInt32,
        totalActiveTransactionsAfter: UInt32,
        safeToSuspend: Bool
    ) {
        self.totalOpenConnectionsAfter = totalOpenConnectionsAfter
        self.totalActiveTransactionsAfter = totalActiveTransactionsAfter
        self.safeToSuspend = safeToSuspend
    }
}

/// Strictly synchronous seam mirroring `crates/goat2-client-ffi` `NativeClientHandle` 1:1.
/// Implemented by `UniFFINativeClientBridge` when `GoatClientCore` is linked, and injectable
/// in unit tests to verify zero-ping-pong pull-drain, canonical wire method normalization,
/// and dual-SQLite `0xdead10cc` quiesce without mock/fake fallbacks in production.
public protocol NativeClientFFIBridge: AnyObject, Sendable {
    var storageDirectory: URL? { get }

    func subscribeWake(
        _ onWake: @escaping @Sendable (_ revision: UInt64, _ pendingChanges: UInt64) -> Void
    ) throws -> UInt64
    func unsubscribeWake(_ subscriptionID: UInt64) throws -> Bool
    func drainChanges(byteBudget: UInt64) throws -> NativeChangeBatch
    func setActiveSurface(_ surface: NativeClientSurface, nowMs: UInt64) throws
    func attachSocket(environmentID: String, socketID: String, nowMs: UInt64) throws -> UInt64
    func onSocketClosed(
        environmentID: String,
        socketID: String,
        attachmentEpoch: UInt64,
        closeCode: UInt16?,
        reason: String,
        nowMs: UInt64
    ) throws
    func sendRpcRequest(
        _ spec: NativeRpcRequestSpec,
        socketID: String,
        attachmentEpoch: UInt64,
        clientRequestID: String?,
        sendViaPen: Bool,
        nowMs: UInt64
    ) throws -> NativeRpcOutboundFrame
    func ingestRawFrame(
        environmentID: String,
        socketID: String,
        attachmentEpoch: UInt64,
        rawJSON: String,
        nowMs: UInt64
    ) throws
    func flushCoalesced(nowMs: UInt64) throws -> UInt64
    func willResignActive(nowMs: UInt64) throws
    func quiesceAndClose(deadlineMs: UInt64, nowMs: UInt64) throws -> NativeQuiesceReport
    func backgroundTimeExpiring(nowMs: UInt64) throws -> NativeQuiesceReport
    func resumeWrites(nowMs: UInt64) throws
    func trimMemory(keepActiveSurface: Bool) throws
    func ffiMetrics() -> FfiBoundaryMetricsSnapshot
    func resetFfiMetrics()
    func canonicalHostWsMethod(_ method: String) -> String
}

/// Wires `NativeClientFFIBridge` (dual-SQLite `conversations.sqlite` + `shell-store.sqlite`) into
/// `GoatAppBootstrap.suspensionCoordinator` for deterministic `0xdead10cc` protection.
public final class NativeClientSuspensionParticipant: SuspensionQuiesceParticipant, @unchecked Sendable {
    private let bridge: any NativeClientFFIBridge
    private let nowMsProvider: @Sendable () -> UInt64
    private let lock = NSLock()
    private var openConnections: Int = 0
    private var lastQuiesceReport: NativeQuiesceReport?

    public init(
        bridge: any NativeClientFFIBridge,
        nowMsProvider: @escaping @Sendable () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970 * 1_000)) }
    ) {
        self.bridge = bridge
        self.nowMsProvider = nowMsProvider
    }

    public var openConnectionCount: Int {
        lock.withLock { openConnections }
    }

    public var latestQuiesceReport: NativeQuiesceReport? {
        lock.withLock { lastQuiesceReport }
    }

    public func pauseWrites() {
        try? bridge.willResignActive(nowMs: nowMsProvider())
    }

    public func quiesceAndClose(generation: UInt64, deadlineMs: Int) {
        let clamped = UInt64(max(0, deadlineMs))
        do {
            let report = try bridge.quiesceAndClose(deadlineMs: clamped, nowMs: nowMsProvider())
            lock.withLock {
                lastQuiesceReport = report
                let reportedOpen = Int(report.totalOpenConnectionsAfter)
                openConnections = report.safeToSuspend ? reportedOpen : max(1, reportedOpen)
            }
        } catch {
            lock.withLock {
                openConnections = max(1, openConnections)
            }
        }
        if let dir = bridge.storageDirectory {
            try? GoatConversationCacheStorage.protectDatabaseFiles(in: dir)
        }
    }

    public func interruptActiveDrain(generation: UInt64) {
        do {
            let report = try bridge.backgroundTimeExpiring(nowMs: nowMsProvider())
            lock.withLock {
                lastQuiesceReport = report
                let reportedOpen = Int(report.totalOpenConnectionsAfter)
                openConnections = report.safeToSuspend ? reportedOpen : max(1, reportedOpen)
            }
        } catch {
            lock.withLock {
                openConnections = max(1, openConnections)
            }
        }
        if let dir = bridge.storageDirectory {
            try? GoatConversationCacheStorage.protectDatabaseFiles(in: dir)
        }
    }

    public func willEnterForeground() {
        try? bridge.resumeWrites(nowMs: nowMsProvider())
        if let dir = bridge.storageDirectory {
            try? GoatConversationCacheStorage.protectDatabaseFiles(in: dir)
        }
    }

    public func didBecomeActive() {
        try? bridge.resumeWrites(nowMs: nowMsProvider())
    }
}
