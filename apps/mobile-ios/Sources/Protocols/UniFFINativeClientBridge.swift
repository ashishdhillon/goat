import Foundation
#if canImport(GoatClientCore)
import GoatClientCore
#endif

/// Runtime factory connecting `apps/mobile-ios` to the linked `M1-INT` UniFFI `NativeClientHandle`.
/// Never fabricates fake data when `GoatClientCore` is not linked into the binary.
public enum GoatNativeClientRuntime {
    public static var isUniFFILinked: Bool {
        #if canImport(GoatClientCore)
        return true
        #else
        return false
        #endif
    }

    /// Creates a real `NativeClientHandle`-backed bridge preparing both `conversations.sqlite`
    /// and sibling `shell-store.sqlite` with `completeUntilFirstUserAuthentication` + backup exclusion.
    /// Returns `nil` when `GoatClientCore` UniFFI binary is not linked in this build.
    public static func makeDefaultBridge(storageDirectory: URL? = nil) throws -> (any NativeClientFFIBridge)? {
        #if canImport(GoatClientCore)
        let dir = try storageDirectory ?? GoatConversationCacheStorage.defaultDirectory()
        try GoatConversationCacheStorage.prepare(directory: dir)
        let conversationsPath = dir
            .appendingPathComponent(GoatConversationCacheStorage.fileName)
            .path
        let shellStorePath = dir
            .appendingPathComponent(GoatConversationCacheStorage.shellStoreFileName)
            .path
        return try UniFFINativeClientBridge(
            conversationsDBPath: conversationsPath,
            shellStoreDBPath: shellStorePath,
            storageDirectory: dir
        )
        #else
        return nil
        #endif
    }
}

#if canImport(GoatClientCore)
private final class UniFFIWakeListenerAdapter: NativeClientWakeListener, @unchecked Sendable {
    private let handler: @Sendable (_ revision: UInt64, _ pendingChanges: UInt64) -> Void

    init(_ handler: @escaping @Sendable (_ revision: UInt64, _ pendingChanges: UInt64) -> Void) {
        self.handler = handler
    }

    func onNativeChangesAvailable(signal: FfiNativeWakeSignal) throws {
        handler(signal.revision, signal.pendingChanges)
    }
}

/// Real Swift 6 UniFFI adapter directly wrapping `GoatClientCore.NativeClientHandle`.
public final class UniFFINativeClientBridge: NativeClientFFIBridge, @unchecked Sendable {
    public let handle: NativeClientHandle
    public let storageDirectory: URL?

    public init(
        conversationsDBPath: String,
        shellStoreDBPath: String? = nil,
        storageDirectory: URL? = nil
    ) throws {
        var config = defaultNativeClientConfig(conversationsDbPath: conversationsDBPath)
        config.shellStorePath = shellStoreDBPath
        self.handle = try NativeClientHandle(config: config)
        self.storageDirectory = storageDirectory
    }

    public func subscribeWake(
        _ onWake: @escaping @Sendable (_ revision: UInt64, _ pendingChanges: UInt64) -> Void
    ) throws -> UInt64 {
        try handle.subscribeWake(listener: UniFFIWakeListenerAdapter(onWake))
    }

    public func unsubscribeWake(_ subscriptionID: UInt64) throws -> Bool {
        try handle.unsubscribeWake(subscriptionId: subscriptionID)
    }

    public func drainChanges(byteBudget: UInt64) throws -> NativeChangeBatch {
        let batch = try handle.drainChanges(byteBudget: byteBudget)
        return NativeChangeBatch(
            revision: batch.revision,
            changes: batch.changes.map(Self.mapChange),
            hasMore: batch.hasMore,
            approxBytes: batch.approxBytes
        )
    }

    public func setActiveSurface(_ surface: NativeClientSurface, nowMs: UInt64) throws {
        try handle.setActiveSurface(surface: Self.mapSurface(surface), nowMs: nowMs)
    }

    public func attachSocket(environmentID: String, socketID: String, nowMs: UInt64) throws -> UInt64 {
        let outcome = try handle.attachSocket(
            environmentId: environmentID,
            socketId: socketID,
            nowMs: nowMs
        )
        return outcome.attachmentEpoch
    }

    public func onSocketClosed(
        environmentID: String,
        socketID: String,
        attachmentEpoch: UInt64,
        closeCode: UInt16?,
        reason: String,
        nowMs: UInt64
    ) throws {
        try handle.onSocketClosed(
            environmentId: environmentID,
            socketId: socketID,
            attachmentEpoch: attachmentEpoch,
            closeCode: closeCode,
            reason: reason,
            nowMs: nowMs
        )
    }

    public func sendRpcRequest(
        _ spec: NativeRpcRequestSpec,
        socketID: String,
        attachmentEpoch: UInt64,
        clientRequestID: String?,
        sendViaPen: Bool,
        nowMs: UInt64
    ) throws -> NativeRpcOutboundFrame {
        let canonical = GoatClientCore.canonicalHostWsMethod(method: spec.method)
        let ffiSpec = FfiRpcRequestSpec(
            environmentId: spec.environmentID,
            method: canonical,
            paramsJson: spec.paramsJSON,
            timeoutMs: spec.timeoutMs
        )
        let outbound = try handle.sendRpcRequest(
            spec: ffiSpec,
            socketId: socketID,
            attachmentEpoch: attachmentEpoch,
            clientRequestId: clientRequestID,
            sendViaPen: sendViaPen,
            nowMs: nowMs
        )
        return NativeRpcOutboundFrame(
            environmentID: outbound.environmentId,
            socketID: outbound.socketId,
            attachmentEpoch: outbound.attachmentEpoch,
            requestID: outbound.requestId,
            clientRequestID: outbound.clientRequestId,
            subscriptionID: outbound.subscriptionId,
            payloadJSON: outbound.payloadJson
        )
    }

    public func ingestRawFrame(
        environmentID: String,
        socketID: String,
        attachmentEpoch: UInt64,
        rawJSON: String,
        nowMs: UInt64
    ) throws {
        _ = try handle.ingestRawFrame(
            environmentId: environmentID,
            socketId: socketID,
            attachmentEpoch: attachmentEpoch,
            rawJson: rawJSON,
            nowMs: nowMs
        )
    }

    public func flushCoalesced(nowMs: UInt64) throws -> UInt64 {
        try handle.flushCoalesced(nowMs: nowMs)
    }

    public func willResignActive(nowMs: UInt64) throws {
        _ = try handle.willResignActive(nowMs: nowMs)
    }

    public func quiesceAndClose(deadlineMs: UInt64, nowMs: UInt64) throws -> NativeQuiesceReport {
        let report = try handle.quiesceAndClose(deadlineMs: deadlineMs, nowMs: nowMs)
        return NativeQuiesceReport(
            totalOpenConnectionsAfter: report.totalOpenConnectionsAfter,
            totalActiveTransactionsAfter: report.totalActiveTransactionsAfter,
            safeToSuspend: report.safeToSuspend
        )
    }

    public func backgroundTimeExpiring(nowMs: UInt64) throws -> NativeQuiesceReport {
        let report = try handle.backgroundTimeExpiring(nowMs: nowMs)
        return NativeQuiesceReport(
            totalOpenConnectionsAfter: report.totalOpenConnectionsAfter,
            totalActiveTransactionsAfter: report.totalActiveTransactionsAfter,
            safeToSuspend: report.safeToSuspend
        )
    }

    public func resumeWrites(nowMs: UInt64) throws {
        _ = try handle.resumeWrites(nowMs: nowMs)
    }

    public func trimMemory(keepActiveSurface: Bool) throws {
        _ = try handle.trimMemory(keepActiveSurface: keepActiveSurface)
    }

    public func ffiMetrics() -> FfiBoundaryMetricsSnapshot {
        let m = handle.ffiMetrics()
        return FfiBoundaryMetricsSnapshot(
            rustInternalEventsTotal: m.rustInternalEventsTotal,
            ffiCallsTotal: m.ffiCallsTotal,
            ffiBytesOutTotal: m.ffiBytesOutTotal,
            wakeSignalsTotal: m.wakeSignalsTotal,
            coalescedBatchesTotal: m.coalescedBatchesTotal,
            offscreenSuppressedEventsTotal: m.offscreenSuppressedEventsTotal
        )
    }

    public func resetFfiMetrics() {
        handle.resetFfiMetrics()
    }

    public func canonicalHostWsMethod(_ method: String) -> String {
        GoatClientCore.canonicalHostWsMethod(method: method)
    }

    private static func mapSurface(_ surface: NativeClientSurface) -> FfiClientSurface {
        switch surface {
        case .workspace:
            return .workspace
        case .thread(let envID, let threadID):
            return .thread(environmentId: envID, threadId: threadID)
        case .bot(let envID, let botID):
            return .bot(environmentId: envID, botId: botID)
        case .terminal(let envID, let threadID, let sessionID):
            return .terminal(environmentId: envID, threadId: threadID, sessionId: sessionID)
        case .review(let envID, let threadID):
            return .review(environmentId: envID, threadId: threadID)
        case .background:
            return .background
        }
    }

    private static func mapChange(_ change: FfiNativeClientChange) -> NativeClientChangeEvent {
        switch change {
        case let .visibleThreadDelta(envID, threadID, itemID, offsetUtf16, text, isFinal, rev):
            return .visibleThreadDelta(
                environmentID: envID,
                threadID: threadID,
                itemID: itemID,
                offsetUtf16: offsetUtf16,
                text: text,
                isFinal: isFinal,
                revision: rev
            )
        case let .inboxSummaryUpdated(needsYou, running, unreadDone, totalUnread, rev):
            return .inboxSummaryUpdated(
                needsYouCount: needsYou,
                runningCount: running,
                unreadDoneCount: unreadDone,
                totalUnreadCount: totalUnread,
                revision: rev
            )
        case let .workspaceInvalidated(envID, rev):
            return .workspaceInvalidated(environmentID: envID, revision: rev)
        case let .socketStateChanged(envID, socketID, connected, epoch, closeCode, rev):
            return .socketStateChanged(
                environmentID: envID,
                socketID: socketID,
                connected: connected,
                attachmentEpoch: epoch,
                closeCode: closeCode,
                revision: rev
            )
        case let .rpcResponseReceived(envID, reqID, method, ok, resultJSON, errorCode, rev):
            return .rpcResponseReceived(
                environmentID: envID,
                requestID: reqID,
                method: method,
                ok: ok,
                resultJSON: resultJSON,
                errorCode: errorCode,
                revision: rev
            )
        case let .rpcProgressReceived(envID, reqID, method, frameType, rev):
            return .rpcProgressReceived(
                environmentID: envID,
                requestID: reqID,
                method: method,
                frameType: frameType,
                revision: rev
            )
        case let .outboxDelivered(clientReqID, rev):
            return .outboxDelivered(clientRequestID: clientReqID, revision: rev)
        case let .resyncRequested(subID, threadID, itemID, rev):
            return .resyncRequested(subID: subID, threadID: threadID, itemID: itemID, revision: rev)
        }
    }
}
#endif
