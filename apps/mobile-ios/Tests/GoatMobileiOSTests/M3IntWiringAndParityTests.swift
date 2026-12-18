import Foundation
import Security
import XCTest
@testable import GoatMobileiOSCore

/// Deterministic in-memory `NativeClientFFIBridge` fake proving `LiveGoatCoreClient` pull-drain,
/// canonical wire method normalization, dual-SQLite `0xdead10cc` quiesce, and lock-free FFI metrics.
private final class RecordingNativeClientBridge: NativeClientFFIBridge, @unchecked Sendable {
    let storageDirectory: URL?
    private let lock = NSLock()
    private var wakeHandler: (@Sendable (UInt64, UInt64) -> Void)?
    private var queuedBatches: [NativeChangeBatch] = []
    private var nextEpoch: UInt64 = 1
    private var nextRequestSeq: UInt64 = 1
    private var openConns: UInt32 = 2
    private var metrics = FfiBoundaryMetricsSnapshot(
        rustInternalEventsTotal: 500,
        ffiCallsTotal: 4,
        ffiBytesOutTotal: 8_192,
        wakeSignalsTotal: 2,
        coalescedBatchesTotal: 2,
        offscreenSuppressedEventsTotal: 440
    )

    private(set) var sentRPCMethods: [String] = []
    private(set) var activeSurfaces: [NativeClientSurface] = []
    private(set) var quiesceDeadlines: [UInt64] = []
    private(set) var resumedCount: Int = 0
    var onRPCSent: (@Sendable (_ requestID: String, _ method: String) -> Void)?

    init(storageDirectory: URL? = nil) {
        self.storageDirectory = storageDirectory
    }

    func subscribeWake(_ onWake: @escaping @Sendable (UInt64, UInt64) -> Void) throws -> UInt64 {
        lock.withLock { wakeHandler = onWake }
        return 1
    }

    func unsubscribeWake(_ subscriptionID: UInt64) throws -> Bool {
        lock.withLock { wakeHandler = nil }
        return true
    }

    func enqueueBatchAndWake(_ batch: NativeChangeBatch) {
        let handler = lock.withLock { () -> (@Sendable (UInt64, UInt64) -> Void)? in
            queuedBatches.append(batch)
            return wakeHandler
        }
        handler?(batch.revision, UInt64(batch.changes.count))
    }

    func drainChanges(byteBudget: UInt64) throws -> NativeChangeBatch {
        lock.withLock {
            if queuedBatches.isEmpty {
                return NativeChangeBatch(revision: 0, changes: [], hasMore: false, approxBytes: 0)
            }
            return queuedBatches.removeFirst()
        }
    }

    func setActiveSurface(_ surface: NativeClientSurface, nowMs: UInt64) throws {
        lock.withLock { activeSurfaces.append(surface) }
    }

    func attachSocket(environmentID: String, socketID: String, nowMs: UInt64) throws -> UInt64 {
        lock.withLock {
            let epoch = nextEpoch
            nextEpoch += 1
            return epoch
        }
    }

    func onSocketClosed(
        environmentID: String,
        socketID: String,
        attachmentEpoch: UInt64,
        closeCode: UInt16?,
        reason: String,
        nowMs: UInt64
    ) throws {}

    func sendRpcRequest(
        _ spec: NativeRpcRequestSpec,
        socketID: String,
        attachmentEpoch: UInt64,
        clientRequestID: String?,
        sendViaPen: Bool,
        nowMs: UInt64
    ) throws -> NativeRpcOutboundFrame {
        let (reqID, callback): (String, (@Sendable (String, String) -> Void)?) = lock.withLock {
            let id = "req-\(nextRequestSeq)"
            nextRequestSeq += 1
            sentRPCMethods.append(spec.method)
            return (id, onRPCSent)
        }
        callback?(reqID, spec.method)
        return NativeRpcOutboundFrame(
            environmentID: spec.environmentID,
            socketID: socketID,
            attachmentEpoch: attachmentEpoch,
            requestID: reqID,
            clientRequestID: clientRequestID,
            payloadJSON: "{\"id\":\"\(reqID)\",\"method\":\"\(spec.method)\"}"
        )
    }

    func ingestRawFrame(environmentID: String, socketID: String, attachmentEpoch: UInt64, rawJSON: String, nowMs: UInt64) throws {}
    func flushCoalesced(nowMs: UInt64) throws -> UInt64 { 0 }
    func willResignActive(nowMs: UInt64) throws {}

    func quiesceAndClose(deadlineMs: UInt64, nowMs: UInt64) throws -> NativeQuiesceReport {
        lock.withLock {
            quiesceDeadlines.append(deadlineMs)
            openConns = 0
            return NativeQuiesceReport(totalOpenConnectionsAfter: 0, totalActiveTransactionsAfter: 0, safeToSuspend: true)
        }
    }

    func backgroundTimeExpiring(nowMs: UInt64) throws -> NativeQuiesceReport {
        try quiesceAndClose(deadlineMs: 0, nowMs: nowMs)
    }

    func resumeWrites(nowMs: UInt64) throws {
        lock.withLock { resumedCount += 1 }
    }

    func trimMemory(keepActiveSurface: Bool) throws {}
    func ffiMetrics() -> FfiBoundaryMetricsSnapshot { lock.withLock { metrics } }
    func resetFfiMetrics() { lock.withLock { metrics = FfiBoundaryMetricsSnapshot() } }

    func canonicalHostWsMethod(_ method: String) -> String {
        switch method {
        case "notes.list": return "notes_list"
        case "git.status": return "git_status"
        case "live_view.start": return "live_view_start"
        default: return method
        }
    }
}

final class M3IntWiringAndParityTests: XCTestCase {
    func testLiveGoatCoreClientPullDrainCanonicalRPCQuiesceAndFfiTelemetry() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("m3-int-dual-sqlite-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        for file in GoatConversationCacheStorage.allDatabaseFiles(in: tempDir) {
            try Data().write(to: file)
        }

        let bridge = RecordingNativeClientBridge(storageDirectory: tempDir)
        let client = try LiveGoatCoreClient(bridge: bridge, identity: .preview)

        let epoch = try client.attachHostSocket(environmentID: "env-mac-1", machineName: "mac-studio", socketID: "sock-1")
        XCTAssertEqual(epoch, 1)

        // Coalesced pull-drain loop receives visible thread delta without ping-pong.
        bridge.enqueueBatchAndWake(
            NativeChangeBatch(
                revision: 1,
                changes: [
                    .visibleThreadDelta(
                        environmentID: "env-mac-1",
                        threadID: "thr-42",
                        itemID: "item-1",
                        offsetUtf16: 0,
                        text: "Streaming chunk",
                        isFinal: true,
                        revision: 1
                    ),
                ],
                hasMore: false,
                approxBytes: 128
            )
        )
        client.drainPendingChangesSynchronously()
        XCTAssertEqual(
            client.latestStreamingDelta(for: HostScopedThreadID(machineID: "env-mac-1", threadID: "thr-42")),
            "Streaming chunk"
        )
        XCTAssertEqual(client.drainedChangeCount, 1)

        // Canonical host RPC dispatch normalizes method and resolves via pull-drain response.
        let rpcSentSignal = DispatchSemaphore(value: 0)
        bridge.onRPCSent = { _, _ in rpcSentSignal.signal() }
        let rpcTask = Task {
            try await client.performCanonicalRPC(method: "notes.list", params: ["limit": 10], environmentID: "env-mac-1")
        }
        XCTAssertEqual(rpcSentSignal.wait(timeout: .now() + .seconds(2)), .success)
        // Yield once so LiveGoatCoreClient registers the continuation before draining.
        await Task.yield()
        bridge.enqueueBatchAndWake(
            NativeChangeBatch(
                revision: 2,
                changes: [
                    .rpcResponseReceived(
                        environmentID: "env-mac-1",
                        requestID: "req-1",
                        method: "notes_list",
                        ok: true,
                        resultJSON: "{\"notes\":[]}",
                        errorCode: nil,
                        revision: 2
                    ),
                ],
                hasMore: false,
                approxBytes: 64
            )
        )
        client.drainPendingChangesSynchronously()
        let result = try await rpcTask.value
        XCTAssertEqual(result, "{\"notes\":[]}")
        XCTAssertEqual(bridge.sentRPCMethods, ["notes_list"])

        // Dual-SQLite 0xdead10cc quiesce protects BOTH conversations.sqlite and shell-store.sqlite.
        let participant = client.makeSuspensionParticipant()
        participant.quiesceAndClose(generation: 1, deadlineMs: 1_500)
        XCTAssertEqual(participant.openConnectionCount, 0)
        XCTAssertEqual(participant.latestQuiesceReport?.safeToSuspend, true)
        XCTAssertEqual(bridge.quiesceDeadlines, [1_500])
        for file in GoatConversationCacheStorage.allDatabaseFiles(in: tempDir) {
            let values = try file.resourceValues(forKeys: [.isExcludedFromBackupKey])
            XCTAssertEqual(values.isExcludedFromBackup, true, "Missing backup exclusion on \(file.lastPathComponent)")
        }

        // FFI telemetry HUD surfaced through DiagnosticsService.
        let diagService = PreviewDiagnosticsService(ffiMetricsProvider: client)
        let diagSnapshot = try await diagService.loadDiagnostics(identity: .preview)
        XCTAssertEqual(diagSnapshot.ffiMetrics?.rustInternalEventsTotal, 500)
        XCTAssertEqual(diagSnapshot.ffiMetrics?.offscreenSuppressedEventsTotal, 440)
        let export = try await diagService.buildRedactedExport(identity: .preview)
        XCTAssertTrue(export.payload.contains("ffi_rust_internal_events: 500"))
    }

    func testHostScopedThreadIDNeverUsesMachineNameFallback() {
        let summary = ThreadSummary(
            id: "thr-1",
            title: "Shared Name Thread",
            projectName: "goat",
            machineName: "My MacBook",
            previewText: "Hello",
            updatedRelativeLabel: "1m",
            runState: .idle,
            unreadCount: 0,
            isPinned: false
        )
        XCTAssertEqual(summary.machineID, "")
        XCTAssertEqual(summary.hostScopedID, HostScopedThreadID(machineID: "", threadID: "thr-1"))

        let scoped = HostScopedThreadID(machineID: "env-a", threadID: "thr-1")
        XCTAssertEqual(scoped.scopedKey, "env-a::thr-1")
        XCTAssertEqual(HostScopedThreadID.parse("env-a::thr-1"), scoped)
    }

    func testPairingParserMatchesPairingTSAndDeepLinkRouterResolvesAllM4Surfaces() throws {
        // PairingParser parity with apps/mobile/src/features/connection/pairing.ts
        XCTAssertTrue(PairingParser.isIPLiteral("192.168.1.42"))
        XCTAssertTrue(PairingParser.isIPLiteral("100.64.0.1:47021"))
        XCTAssertTrue(PairingParser.isIPLiteral("[fd7a:115c::1]"))
        XCTAssertFalse(PairingParser.isIPLiteral("relay.goat.si"))
        XCTAssertTrue(PairingParser.looksLikeGoat2Pairing(host: "192.168.1.10:47021", code: "123 456"))
        XCTAssertTrue(PairingParser.looksLikeGoat2Pairing(host: "host.local:47022", code: ""))

        let wrappedQR = "t3code://pair?pairingUrl=https%3A%2F%2F192.168.1.42%3A8443%2F%23token%3Dabc123"
        let extracted = try PairingParser.extractPairingURLFromQRPayload(wrappedQR)
        XCTAssertEqual(extracted, "https://192.168.1.42:8443/#token=abc123")
        let parsed = PairingParser.parsePairingURL(extracted)
        XCTAssertEqual(parsed.host, "https://192.168.1.42:8443")
        XCTAssertEqual(parsed.code, "abc123")

        // Deep link resolution for pairing, host-scoped threads, M4-A, M4-B, and M4-C
        XCTAssertEqual(
            GoatDeepLinkRouter.resolve(urlString: "goat2://thread/env-1/thr-9"),
            .thread(HostScopedThreadID(machineID: "env-1", threadID: "thr-9"))
        )
        XCTAssertEqual(GoatDeepLinkRouter.resolve(urlString: "goat2://diff"), .m4a(.diffViewer))
        XCTAssertEqual(GoatDeepLinkRouter.resolve(urlString: "goat2://files"), .m4a(.filesBrowser))
        XCTAssertEqual(GoatDeepLinkRouter.resolve(urlString: "goat2://terminal"), .m4a(.terminal))
        XCTAssertEqual(GoatDeepLinkRouter.resolve(urlString: "goat2://prs"), .m4a(.pullRequests))
        XCTAssertEqual(GoatDeepLinkRouter.resolve(urlString: "goat2://git-write"), .m4b(.gitWrite))
        XCTAssertEqual(GoatDeepLinkRouter.resolve(urlString: "goat2://notes"), .m4b(.notes))
        XCTAssertEqual(GoatDeepLinkRouter.resolve(urlString: "goat2://memory"), .m4b(.memory))
        XCTAssertEqual(GoatDeepLinkRouter.resolve(urlString: "goat2://media-studio"), .m4b(.mediaStudio))
        XCTAssertEqual(GoatDeepLinkRouter.resolve(urlString: "goat2://live-view"), .m4b(.liveView))
        XCTAssertEqual(GoatDeepLinkRouter.resolve(urlString: "goat2://settings"), .m4c(.settings))
        XCTAssertEqual(GoatDeepLinkRouter.resolve(urlString: "goat2://diagnostics"), .m4c(.diagnostics))
        XCTAssertNil(GoatDeepLinkRouter.resolve(urlString: "javascript://evil"))
        XCTAssertNil(GoatDeepLinkRouter.resolve(urlString: "goat2://../settings"))
    }

    func testMigratorMigratesOutboxDEKsAndLegacyConnectionsV0() async {
        let gate = ProtectedDataGate(provider: FakeProtectedDataProvider(available: true))
        let backend = InMemoryKeychainBackend()
        let legacyV0JSON = """
        [{"environmentId":"env:prod/1","label":"Studio"}]
        """
        let expectedDekKey = LegacyExpoSecureStoreKeys.offlineOutboxDekKey(
            encodedEnvironmentID: LegacyExpoSecureStoreKeys.encodeSecureKeySegment("env:prod/1")
        )
        backend.seedLegacy(service: "app:no-auth", logicalKey: LegacyExpoSecureStoreKeys.legacyConnectionsV0, value: legacyV0JSON)
        backend.seedLegacy(service: "app:no-auth", logicalKey: expectedDekKey, value: "dek-secret-hex")

        let reader = LegacyExpoSecureStoreReader(backend: backend, protectedDataGate: gate)
        let migrator = LegacyExpoSecureStoreMigrator(
            reader: reader,
            protectedDataGate: gate,
            localCatalogMetadataProvider: StubEmptyCatalogProvider()
        )
        let outcome = await migrator.runMigration(waitForUnlock: false)
        guard case .completed(let report) = outcome else {
            return XCTFail("Expected completed migration, got \(outcome)")
        }
        XCTAssertTrue(report.migratedKeys.contains(expectedDekKey), "Outbox DEK must be migrated")
        XCTAssertTrue(report.migratedKeys.contains(LegacyExpoSecureStoreKeys.legacyConnectionsV0), "goat.connections v0 must be migrated")
        // Outbox DEK (leaf) must be migrated before legacy connections v0 (parent).
        let dekIdx = report.migratedKeys.firstIndex(of: expectedDekKey) ?? Int.max
        let v0Idx = report.migratedKeys.firstIndex(of: LegacyExpoSecureStoreKeys.legacyConnectionsV0) ?? -1
        XCTAssertLessThan(dekIdx, v0Idx)
    }

    @MainActor
    func testWorkspaceViewModelHandlesM4ARoutesM4BRoutesM4CRoutesAndDeepLinks() {
        let vm = WorkspaceViewModel(client: PreviewGoatCoreClient(), identity: .preview)
        XCTAssertTrue(vm.handleDeepLink(URL(string: "goat2://diagnostics")!))
        XCTAssertEqual(vm.activeM4CRoute, .diagnostics)
        XCTAssertTrue(vm.handleDeepLink(URL(string: "goat2://live-view")!))
        XCTAssertEqual(vm.activeM4BRoute, .liveView)
        XCTAssertNil(vm.activeM4CRoute)
        XCTAssertTrue(vm.handleDeepLink(URL(string: "goat2://terminal")!))
        XCTAssertEqual(vm.activeM4ARoute, .terminal)
        XCTAssertNil(vm.activeM4BRoute)
    }

    @MainActor
    func testDiagnosticsViewModelPreservesFfiTelemetrySnapshotOnLoad() async {
        let provider = StubFfiMetricsProvider(
            metrics: FfiBoundaryMetricsSnapshot(
                rustInternalEventsTotal: 999,
                ffiCallsTotal: 11,
                ffiBytesOutTotal: 8_192,
                wakeSignalsTotal: 6,
                coalescedBatchesTotal: 5,
                offscreenSuppressedEventsTotal: 420
            )
        )
        let service = PreviewDiagnosticsService(ffiMetricsProvider: provider)
        let vm = DiagnosticsViewModel(service: service, identity: .preview)
        await vm.load()
        XCTAssertEqual(vm.snapshot?.ffiMetrics?.rustInternalEventsTotal, 999)
        XCTAssertEqual(vm.snapshot?.ffiMetrics?.ffiCallsTotal, 11)
        XCTAssertEqual(vm.snapshot?.ffiMetrics?.offscreenSuppressedEventsTotal, 420)
    }

    func testRound1C4SecurityAndHostIsolationFixes() async throws {
        // P1-6: Reject percent-encoded traversal and nested non-http(s) pairing URL smuggling.
        XCTAssertNil(GoatDeepLinkRouter.resolve(urlString: "goat2://thread/%2e%2e/secret"))
        XCTAssertNotNil(PairingParser.validate(.pairingURI("goat2://pair?url=file:///etc/passwd"), urlScheme: "goat2"))
        XCTAssertNotNil(PairingParser.validate(.pairingURI("http://public.example.com/pair"), urlScheme: "goat2"))
        XCTAssertNil(PairingParser.validate(.pairingURI("http://192.168.1.10:3773/pair"), urlScheme: "goat2"))

        // P0-5: Unconfigured M4-B Release clients fail closed rather than returning fake fixtures.
        let unconfiguredM4B = M4BParityClients.unconfigured()
        do {
            _ = try await unconfiguredM4B.gitWrite.loadSnapshot()
            XCTFail("Expected UnconfiguredM4BError")
        } catch is UnconfiguredM4BError {
            // Expected fail-closed behavior.
        }

        // Design Audit: PreviewGoatCoreClient.launchBotPrompt sets real machineID instead of machineName.
        let preview = PreviewGoatCoreClient()
        let snap = try await preview.loadWorkspaceSnapshot()
        if let firstBot = snap.bots.first {
            let created = try await preview.launchBotPrompt(botID: firstBot.id, prompt: "Check PR", modelID: nil)
            XCTAssertTrue(snap.machines.contains(where: { $0.id == created.machineID }))
        }
    }
}

private struct StubFfiMetricsProvider: FfiMetricsProvider, Sendable {
    let metrics: FfiBoundaryMetricsSnapshot
    func currentFfiMetrics() -> FfiBoundaryMetricsSnapshot { metrics }
}

private struct StubEmptyCatalogProvider: LocalCatalogMetadataProvider {
    func readCatalogMetadataEnvelopeJSON() throws -> String? { nil }
}
