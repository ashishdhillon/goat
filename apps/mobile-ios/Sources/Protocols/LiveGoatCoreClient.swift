import Foundation

/// Live `M1-INT` Megazord `GoatCoreClientProtocol` implementation wired directly to `NativeClientFFIBridge`
/// (`NativeClientHandle`).
///
/// Architecture invariants:
/// - **Zero FFI ping-pong**: subscribes once via `subscribeWake` and drains `drainChanges(byteBudget: 0)`
///   serially on `drainQueue` until `!batch.hasMore`.
/// - **Canonical wire normalization**: every RPC passes through `bridge.canonicalHostWsMethod(...)`
///   and `bridge.sendRpcRequest(...)` over an attached socket (`environmentID` + `socketID` + `attachmentEpoch`).
/// - **Dual-SQLite `0xdead10cc` quiesce**: exposes `makeSuspensionParticipant()` for `GoatAppBootstrap`.
/// - **Lock-free FFI telemetry**: implements `FfiMetricsProvider` surfacing `FfiBoundaryMetricsSnapshot` in Diagnostics.
public final class LiveGoatCoreClient: GoatCoreClientProtocol, FfiMetricsProvider, @unchecked Sendable {
    public struct AttachedSocketState: Sendable, Equatable {
        public let environmentID: String
        public let socketID: String
        public let attachmentEpoch: UInt64
        public let connected: Bool

        public init(environmentID: String, socketID: String, attachmentEpoch: UInt64, connected: Bool) {
            self.environmentID = environmentID
            self.socketID = socketID
            self.attachmentEpoch = attachmentEpoch
            self.connected = connected
        }
    }

    public let bridge: any NativeClientFFIBridge
    public let identity: GoatAppIdentity
    private let drainQueue: DispatchQueue
    let nowMsProvider: @Sendable () -> UInt64

    let lock = NSLock()
    private var wakeSubscriptionID: UInt64?
    private var drainScheduled = false
    private var drainPending = false
    var attachedSockets: [String: AttachedSocketState] = [:]
    var activeEnvironmentID: String?
    var machines: [MachineSummary] = []
    var threads: [ThreadSummary] = []
    var inboxItems: [InboxDecisionItem] = []
    private var latestVisibleDeltas: [HostScopedThreadID: String] = [:]
    var notificationPrivacy: NotificationPrivacyMode = .safeGeneric
    var appearancePreference: AppearancePreference = .system
    private var pendingRPCs: [String: (environmentID: String, continuation: CheckedContinuation<Result<String?, GoatCoreError>, Never>)] = [:]
    private var earlyRPCResponses: [String: Result<String?, GoatCoreError>] = [:]
    private var observedChangeCount: UInt64 = 0

    public init(
        bridge: any NativeClientFFIBridge,
        identity: GoatAppIdentity = .current(),
        drainQueue: DispatchQueue = DispatchQueue(label: "si.goat.native.megazord.drain", qos: .userInitiated),
        nowMsProvider: @escaping @Sendable () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970 * 1_000)) }
    ) throws {
        self.bridge = bridge
        self.identity = identity
        self.drainQueue = drainQueue
        self.nowMsProvider = nowMsProvider

        let subID = try bridge.subscribeWake { [weak self] _, _ in
            self?.scheduleDrain()
        }
        lock.withLock {
            self.wakeSubscriptionID = subID
        }
    }

    deinit {
        let subID = lock.withLock { wakeSubscriptionID }
        if let subID {
            _ = try? bridge.unsubscribeWake(subID)
        }
        failAllPendingRPCs(with: .rpcFailure(message: "LiveGoatCoreClient was deallocated."))
    }

    /// Creates a `SuspensionQuiesceParticipant` driving `will_resign_active`, `quiesce_and_close`,
    /// `background_time_expiring`, and `resume_writes` on the underlying `NativeClientHandle`.
    public func makeSuspensionParticipant() -> NativeClientSuspensionParticipant {
        NativeClientSuspensionParticipant(bridge: bridge, nowMsProvider: nowMsProvider)
    }

    /// Lock-free FFI boundary telemetry snapshot for M4-C Diagnostics.
    public func currentFfiMetrics() -> FfiBoundaryMetricsSnapshot {
        bridge.ffiMetrics()
    }

    /// Number of pull-drained `FfiNativeClientChange` items processed by this client.
    public var drainedChangeCount: UInt64 {
        lock.withLock { observedChangeCount }
    }

    /// Latest coalesced streaming delta text received for a host-scoped thread.
    public func latestStreamingDelta(for key: HostScopedThreadID) -> String? {
        lock.withLock { latestVisibleDeltas[key] }
    }

    /// Updates active UI surface inside Rust so offscreen thread traffic is suppressed before crossing FFI.
    public func setActiveSurface(_ surface: NativeClientSurface) throws {
        try bridge.setActiveSurface(surface, nowMs: nowMsProvider())
    }

    /// Attaches a host transport socket to the Rust Megazord pipeline and records its monotonic epoch.
    @discardableResult
    public func attachHostSocket(
        environmentID: String,
        machineName: String,
        socketID: String,
        transportLabel: String = "Pen Relay",
        hostAddress: String = ""
    ) throws -> UInt64 {
        let epoch = try bridge.attachSocket(
            environmentID: environmentID,
            socketID: socketID,
            nowMs: nowMsProvider()
        )
        lock.withLock {
            attachedSockets[environmentID] = AttachedSocketState(
                environmentID: environmentID,
                socketID: socketID,
                attachmentEpoch: epoch,
                connected: true
            )
            if activeEnvironmentID == nil {
                activeEnvironmentID = environmentID
            }
            let summary = MachineSummary(
                id: environmentID,
                name: machineName,
                transportLabel: transportLabel,
                status: .online,
                activeThreadCount: threads.filter { $0.machineID == environmentID }.count,
                hostAddress: hostAddress
            )
            if let idx = machines.firstIndex(where: { $0.id == environmentID }) {
                machines[idx] = summary
            } else {
                machines.append(summary)
            }
        }
        return epoch
    }

    /// Notifies the Megazord pipeline that a host socket closed.
    public func detachHostSocket(
        environmentID: String,
        socketID: String,
        attachmentEpoch: UInt64,
        closeCode: UInt16? = 1000,
        reason: String = "closed"
    ) throws {
        try bridge.onSocketClosed(
            environmentID: environmentID,
            socketID: socketID,
            attachmentEpoch: attachmentEpoch,
            closeCode: closeCode,
            reason: reason,
            nowMs: nowMsProvider()
        )
        lock.withLock {
            if let current = attachedSockets[environmentID], current.socketID == socketID {
                attachedSockets[environmentID] = AttachedSocketState(
                    environmentID: environmentID,
                    socketID: socketID,
                    attachmentEpoch: attachmentEpoch,
                    connected: false
                )
            }
        }
    }

    /// Drains any pending coalesced changes immediately (useful in deterministic tests).
    public func drainPendingChangesSynchronously() {
        drainQueue.sync {
            self.drainLoop()
        }
    }

    // MARK: - Pull-Drain Loop (Zero FFI Ping-Pong)

    private func scheduleDrain() {
        let shouldDispatch = lock.withLock { () -> Bool in
            drainPending = true
            guard !drainScheduled else { return false }
            drainScheduled = true
            return true
        }
        guard shouldDispatch else { return }
        drainQueue.async { [weak self] in
            self?.drainLoop()
        }
    }

    private func drainLoop() {
        while true {
            let shouldRun = lock.withLock { () -> Bool in
                if drainPending {
                    drainPending = false
                    return true
                }
                drainScheduled = false
                return false
            }
            guard shouldRun else { return }
            while true {
                guard let batch = try? bridge.drainChanges(byteBudget: 0) else { break }
                for change in batch.changes {
                    applyChange(change)
                }
                if !batch.hasMore {
                    break
                }
            }
        }
    }

    private func applyChange(_ change: NativeClientChangeEvent) {
        var rpcToResolve: (CheckedContinuation<Result<String?, GoatCoreError>, Never>, Result<String?, GoatCoreError>)?
        var disconnectedPending: [CheckedContinuation<Result<String?, GoatCoreError>, Never>] = []
        var disconnectedEnvID: String?
        lock.withLock {
            observedChangeCount &+= 1
            switch change {
            case let .visibleThreadDelta(envID, threadID, _, _, text, isFinal, _):
                let key = HostScopedThreadID(machineID: envID, threadID: threadID)
                if isFinal && text.isEmpty {
                    latestVisibleDeltas[key] = latestVisibleDeltas[key] ?? ""
                } else {
                    latestVisibleDeltas[key, default: ""] += text
                }
            case let .socketStateChanged(envID, socketID, connected, epoch, _, _):
                attachedSockets[envID] = AttachedSocketState(
                    environmentID: envID,
                    socketID: socketID,
                    attachmentEpoch: epoch,
                    connected: connected
                )
                if !connected {
                    disconnectedEnvID = envID
                    let doomedKeys = pendingRPCs.compactMap { $0.value.environmentID == envID ? $0.key : nil }
                    for key in doomedKeys {
                        if let entry = pendingRPCs.removeValue(forKey: key) {
                            disconnectedPending.append(entry.continuation)
                        }
                    }
                }
                if let idx = machines.firstIndex(where: { $0.id == envID }) {
                    let existing = machines[idx]
                    machines[idx] = MachineSummary(
                        id: existing.id,
                        name: existing.name,
                        transportLabel: existing.transportLabel,
                        status: connected ? .online : .offline,
                        activeThreadCount: existing.activeThreadCount,
                        routeKind: existing.routeKind,
                        hostAddress: existing.hostAddress,
                        latencyMillis: existing.latencyMillis
                    )
                }
            case let .rpcResponseReceived(_, requestID, method, ok, resultJSON, errorCode, _):
                let result: Result<String?, GoatCoreError>
                if ok {
                    result = .success(resultJSON)
                } else {
                    let codeSuffix = errorCode.map { " (code \($0))" } ?? ""
                    result = .failure(.rpcFailure(message: "RPC \(method) failed\(codeSuffix)."))
                }
                if let entry = pendingRPCs.removeValue(forKey: requestID) {
                    rpcToResolve = (entry.continuation, result)
                } else {
                    if earlyRPCResponses.count >= 128 {
                        earlyRPCResponses.removeAll(keepingCapacity: true)
                    }
                    earlyRPCResponses[requestID] = result
                }
            case .inboxSummaryUpdated, .workspaceInvalidated, .rpcProgressReceived, .outboxDelivered, .resyncRequested:
                break
            }
        }
        if let (cont, result) = rpcToResolve {
            cont.resume(returning: result)
        }
        if let envID = disconnectedEnvID {
            for cont in disconnectedPending {
                cont.resume(returning: .failure(.environmentOffline(environmentID: envID)))
            }
        }
    }

    private func failAllPendingRPCs(with error: GoatCoreError) {
        let pending = lock.withLock { () -> [CheckedContinuation<Result<String?, GoatCoreError>, Never>] in
            let list = pendingRPCs.values.map(\.continuation)
            pendingRPCs.removeAll()
            return list
        }
        for cont in pending {
            cont.resume(returning: .failure(error))
        }
    }

    private func completePendingRPC(requestID: String, with result: Result<String?, GoatCoreError>) {
        let cont: CheckedContinuation<Result<String?, GoatCoreError>, Never>? = lock.withLock {
            if let entry = pendingRPCs.removeValue(forKey: requestID) {
                return entry.continuation
            }
            // Buffer pre-registration cancellation/timeout so withCheckedContinuation resumes
            // immediately instead of inserting a doomed waiter into pendingRPCs.
            if earlyRPCResponses.count >= 128 {
                earlyRPCResponses.removeAll(keepingCapacity: true)
            }
            earlyRPCResponses[requestID] = result
            return nil
        }
        cont?.resume(returning: result)
    }

    // MARK: - Canonical RPC Dispatch Helper

    private func requireAttachedSocket(environmentID explicitEnvID: String? = nil) throws -> AttachedSocketState {
        let resolved: AttachedSocketState? = lock.withLock {
            if let explicitEnvID, !explicitEnvID.isEmpty {
                // Never fall back to a different host when a specific environment was requested.
                if let sock = attachedSockets[explicitEnvID], sock.connected {
                    return sock
                }
                return nil
            }
            if let activeEnvironmentID, let sock = attachedSockets[activeEnvironmentID], sock.connected {
                return sock
            }
            return attachedSockets.values.first(where: \.connected)
        }
        guard let resolved else {
            let env = explicitEnvID ?? lock.withLock { activeEnvironmentID } ?? "unpaired-host"
            throw GoatCoreError.environmentOffline(environmentID: env)
        }
        return resolved
    }

    /// Sends a canonicalized RPC frame through `NativeClientHandle.send_rpc_request` and awaits its response
    /// with cancellation and timeout protection so disconnected or stale RPCs never hang.
    public func performCanonicalRPC(
        method: String,
        params: [String: Any] = [:],
        environmentID: String? = nil,
        sendViaPen: Bool = true,
        timeoutMs: UInt64 = 15_000
    ) async throws -> String? {
        let socket = try requireAttachedSocket(environmentID: environmentID)
        let canonical = bridge.canonicalHostWsMethod(method)
        let paramsData = try JSONSerialization.data(withJSONObject: params, options: [.sortedKeys])
        let paramsJSON = String(decoding: paramsData, as: UTF8.self)
        let spec = NativeRpcRequestSpec(
            environmentID: socket.environmentID,
            method: canonical,
            paramsJSON: paramsJSON,
            timeoutMs: timeoutMs
        )
        let outbound = try bridge.sendRpcRequest(
            spec,
            socketID: socket.socketID,
            attachmentEpoch: socket.attachmentEpoch,
            clientRequestID: nil,
            sendViaPen: sendViaPen,
            nowMs: nowMsProvider()
        )
        guard let requestID = outbound.requestID, !requestID.isEmpty else {
            return nil
        }

        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(timeoutMs))
            self?.completePendingRPC(
                requestID: requestID,
                with: .failure(.rpcFailure(message: "RPC \(canonical) timed out after \(timeoutMs)ms."))
            )
        }
        defer { timeoutTask.cancel() }

        let outcome: Result<String?, GoatCoreError> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: Result<String?, GoatCoreError>? = lock.withLock {
                    if let existing = earlyRPCResponses.removeValue(forKey: requestID) {
                        return existing
                    }
                    if Task.isCancelled {
                        return .failure(.rpcFailure(message: "RPC \(canonical) was cancelled."))
                    }
                    pendingRPCs[requestID] = (environmentID: socket.environmentID, continuation: continuation)
                    return nil
                }
                if let immediate {
                    continuation.resume(returning: immediate)
                }
            }
        } onCancel: { [weak self] in
            self?.completePendingRPC(
                requestID: requestID,
                with: .failure(.rpcFailure(message: "RPC \(canonical) was cancelled."))
            )
        }

        switch outcome {
        case .success(let payload):
            return payload
        case .failure(let error):
            throw error
        }
    }
}
