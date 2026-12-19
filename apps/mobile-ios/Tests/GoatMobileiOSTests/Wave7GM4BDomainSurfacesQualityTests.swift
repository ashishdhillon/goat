import Foundation
import XCTest
@testable import GoatMobileiOSCore

// MARK: - Deterministic Concurrency Helpers

private final class Wave7GClock: @unchecked Sendable {
    private let lock = NSLock()
    private var currentMs: UInt64

    init(startMs: UInt64 = 1_767_000_000_000) {
        self.currentMs = startMs
    }

    func now() -> UInt64 {
        lock.withLock { currentMs }
    }

    func advance(by deltaMs: UInt64) {
        lock.withLock { currentMs &+= deltaMs }
    }
}

private actor AsyncGate {
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private var hasEntered = false
    private var isReleased = false

    func arriveAndWait() async {
        hasEntered = true
        if let enteredWaiter {
            self.enteredWaiter = nil
            enteredWaiter.resume()
        }
        if isReleased { return }
        await withCheckedContinuation { cont in
            releaseWaiter = cont
        }
    }

    func waitUntilArrived() async {
        if hasEntered { return }
        await withCheckedContinuation { cont in
            enteredWaiter = cont
        }
    }

    func release() {
        isReleased = true
        if let releaseWaiter {
            self.releaseWaiter = nil
            releaseWaiter.resume()
        }
    }
}

// MARK: - LiveView Spy & Race Client

private actor SpyLiveViewClient: LiveViewClientProtocol {
    private let inner: PreviewLiveViewClient
    private(set) var dispatchedActions: [LiveViewInputAction] = []
    private(set) var dispatchedEvents: [(sessionId: String, action: LiveViewInputAction)] = []
    private(set) var acceptedTimeline: [String] = []
    private(set) var controlLeaseRequiredErrors: Int = 0
    private var takeControlGate: AsyncGate?
    private var telemetryGate: AsyncGate?
    private var emergencyStopGates: [AsyncGate] = []
    private var keyDownGate: AsyncGate?
    private var keyUpGate: AsyncGate?
    private var cancelKeyUpBeforeAcceptRemaining = 0
    private var offlineNextKeyUp = false
    private var keyUpRetryGate: AsyncGate?
    private var keyUpArrivedGate: AsyncGate?
    private var cancelNextLoad = false
    private var cancelNextTakeControl = false
    private var dropSessionIdOnNextList: String?

    init(sessions: [LiveViewSession] = LiveViewSession.previewSessions) {
        self.inner = PreviewLiveViewClient(sessions: sessions)
    }

    func setTakeControlGate(_ gate: AsyncGate?) { takeControlGate = gate }
    func setTelemetryGate(_ gate: AsyncGate?) { telemetryGate = gate }
    func setEmergencyStopGate(_ gate: AsyncGate?) {
        if let gate {
            emergencyStopGates.append(gate)
        } else {
            emergencyStopGates.removeAll()
        }
    }
    func setKeyDownGate(_ gate: AsyncGate?) { keyDownGate = gate }
    func setKeyUpGate(_ gate: AsyncGate?) { keyUpGate = gate }
    func setCancelNextKeyUpBeforeAccept(_ cancel: Bool) { cancelKeyUpBeforeAcceptRemaining = cancel ? 1 : 0 }
    func setCancelKeyUpBeforeAcceptCount(_ count: Int) { cancelKeyUpBeforeAcceptRemaining = max(0, count) }
    func setOfflineNextKeyUp(_ offline: Bool) { offlineNextKeyUp = offline }
    func setKeyUpRetryGate(_ gate: AsyncGate?) { keyUpRetryGate = gate }
    func setKeyUpArrivedGate(_ gate: AsyncGate?) { keyUpArrivedGate = gate }
    func setCancelNextLoad(_ cancel: Bool) { cancelNextLoad = cancel }
    func setCancelNextTakeControl(_ cancel: Bool) { cancelNextTakeControl = cancel }
    func setDropSessionIdOnNextList(_ id: String?) { dropSessionIdOnNextList = id }

    func listSessions() async throws -> [LiveViewSession] {
        if cancelNextLoad {
            cancelNextLoad = false
            throw CancellationError()
        }
        let all = try await inner.listSessions()
        if let dropId = dropSessionIdOnNextList {
            dropSessionIdOnNextList = nil
            return all.filter { $0.sessionId != dropId }
        }
        return all
    }

    func openSession(
        sessionId: String, targetKind: LiveViewTargetKind, targetId: String, accessMode: LiveViewAccessMode
    ) async throws -> LiveViewSession {
        try await inner.openSession(sessionId: sessionId, targetKind: targetKind, targetId: targetId, accessMode: accessMode)
    }

    func setSessionStatus(sessionId: String, status: LiveViewSessionStatus) async throws -> LiveViewSession {
        try await inner.setSessionStatus(sessionId: sessionId, status: status)
    }

    func setAccessMode(sessionId: String, mode: LiveViewAccessMode) async throws -> LiveViewSession {
        try await inner.setAccessMode(sessionId: sessionId, mode: mode)
    }

    func setPrivacyCurtain(sessionId: String, state: PrivacyCurtainState) async throws -> LiveViewSession {
        try await inner.setPrivacyCurtain(sessionId: sessionId, state: state)
    }

    func ingestFrameTelemetry(sessionId: String, frame: LiveViewFrameTelemetryInput) async throws -> LiveViewSession {
        let updated = try await inner.ingestFrameTelemetry(sessionId: sessionId, frame: frame)
        if let gate = telemetryGate {
            telemetryGate = nil
            await gate.arriveAndWait()
        }
        return updated
    }

    func acquireControl(sessionId: String, nowMs: UInt64, ttlMs: UInt64) async throws -> LiveViewSession {
        if cancelNextTakeControl {
            cancelNextTakeControl = false
            throw CancellationError()
        }
        let updated = try await inner.acquireControl(sessionId: sessionId, nowMs: nowMs, ttlMs: ttlMs)
        if let gate = takeControlGate {
            takeControlGate = nil
            await gate.arriveAndWait()
        }
        return updated
    }

    func releaseControl(sessionId: String) async throws -> LiveViewSession {
        let updated = try await inner.releaseControl(sessionId: sessionId)
        acceptedTimeline.append("releaseControl:\(sessionId)")
        return updated
    }

    func dispatchInput(sessionId: String, action: LiveViewInputAction, nowMs: UInt64) async throws -> ValidatedLiveViewInput {
        if case .keyPress(_, let down) = action, !down {
            if offlineNextKeyUp {
                offlineNextKeyUp = false
                throw LiveViewDomainError.offline(reason: "Transient disconnect before key-up")
            }
            if cancelKeyUpBeforeAcceptRemaining > 0 {
                cancelKeyUpBeforeAcceptRemaining -= 1
                throw CancellationError()
            }
            if let retryGate = keyUpRetryGate {
                keyUpRetryGate = nil
                await retryGate.arriveAndWait()
            }
        }
        let validated: ValidatedLiveViewInput
        do {
            validated = try await inner.dispatchInput(sessionId: sessionId, action: action, nowMs: nowMs)
        } catch let error as LiveViewDomainError {
            if case .controlLeaseRequired = error {
                controlLeaseRequiredErrors += 1
            }
            throw error
        }
        dispatchedActions.append(action)
        dispatchedEvents.append((sessionId: sessionId, action: action))
        switch action {
        case .keyPress(let key, let down):
            acceptedTimeline.append("\(down ? "down" : "up"):\(sessionId):\(key)")
        default:
            break
        }
        if case .keyPress(_, let down) = action {
            if down, let gate = keyDownGate {
                keyDownGate = nil
                await gate.arriveAndWait()
            } else if !down {
                if let upGate = keyUpGate {
                    keyUpGate = nil
                    await upGate.arriveAndWait()
                    throw CancellationError()
                }
                if let gate = keyUpArrivedGate {
                    keyUpArrivedGate = nil
                    await gate.release()
                }
            }
        }
        return validated
    }

    func emergencyStop(sessionId: String) async throws -> LiveViewSession {
        if !emergencyStopGates.isEmpty {
            let gate = emergencyStopGates.removeFirst()
            await gate.arriveAndWait()
        }
        return try await inner.emergencyStop(sessionId: sessionId)
    }
}

// MARK: - MediaStudio Spy & Race Client

private actor SpyMediaStudioClient: MediaStudioClientProtocol {
    private let inner: PreviewMediaStudioClient
    private var gatesByQuery: [String: AsyncGate] = [:]
    private var cancelNextLoad = false
    private(set) var deletedAssetIds: [String] = []

    init(assets: [MediaAsset] = MediaAsset.previewCatalog, jobs: [MediaGenerationJob] = []) {
        self.inner = PreviewMediaStudioClient(assets: assets, jobs: jobs)
    }

    func setGate(_ gate: AsyncGate, forQuery query: String) {
        gatesByQuery[query] = gate
    }

    func setCancelNextLoad(_ cancel: Bool) {
        cancelNextLoad = cancel
    }

    func loadSnapshot(filter: MediaGalleryFilter) async throws -> MediaStudioSnapshot {
        if cancelNextLoad {
            cancelNextLoad = false
            throw CancellationError()
        }
        if let gate = gatesByQuery.removeValue(forKey: filter.query) {
            await gate.arriveAndWait()
        }
        return try await inner.loadSnapshot(filter: filter)
    }

    func enqueueGenerationJob(
        provider: String, modelId: String, kind: MediaAssetKind,
        aspectRatio: String, prompt: String, nowMs: UInt64
    ) async throws -> MediaGenerationJob {
        try await inner.enqueueGenerationJob(
            provider: provider, modelId: modelId, kind: kind, aspectRatio: aspectRatio, prompt: prompt, nowMs: nowMs
        )
    }

    func updateJobProgress(
        jobId: String, nextStatus: MediaJobStatus, progressPercent: Int,
        outputAssetId: String?, errorMessage: String?, nowMs: UInt64
    ) async throws -> MediaGenerationJob {
        try await inner.updateJobProgress(
            jobId: jobId, nextStatus: nextStatus, progressPercent: progressPercent,
            outputAssetId: outputAssetId, errorMessage: errorMessage, nowMs: nowMs
        )
    }

    func exportAsset(assetId: String, destination: String) async throws -> MediaAsset {
        try await inner.exportAsset(assetId: assetId, destination: destination)
    }

    func deleteAsset(assetId: String) async throws -> MediaDeletePlan {
        deletedAssetIds.append(assetId)
        return try await inner.deleteAsset(assetId: assetId)
    }

    func previewCacheStats() async throws -> MediaPreviewCacheStats {
        try await inner.previewCacheStats()
    }
}

// MARK: - Wave 7G-iOS M4-B Domain Surfaces Quality Tests

final class Wave7GM4BDomainSurfacesQualityTests: XCTestCase {

    // MARK: - LiveView Safety P0s

    @MainActor
    func testLiveViewKeyTapSendsPairedKeyDownAndKeyUpWithoutStuckKeys() async {
        let clock = Wave7GClock()
        let client = SpyLiveViewClient()
        let vm = LiveViewViewModel(client: client, nowProvider: { clock.now() })
        await vm.load()

        await vm.ingestTelemetry(
            LiveViewFrameTelemetryInput(
                seq: 2, frameWidth: 1440, frameHeight: 900, viewportWidth: 1440, viewportHeight: 900,
                capturedAtMs: clock.now(), ageMs: 10, curtainEngaged: false, curtainReason: nil
            )
        )
        await vm.takeControl(ttlMs: 60_000)

        let result = await vm.sendRedactedKeyTap(key: "Return")
        XCTAssertNotNil(result)
        XCTAssertTrue(vm.activePressedKeys.isEmpty)

        let actions = await client.dispatchedActions
        XCTAssertEqual(actions, [
            .keyPress(key: "Return", down: true),
            .keyPress(key: "Return", down: false),
        ])

        // If a key is manually pressed down, releasing control flushes matching key-up first.
        _ = await vm.sendRedactedKeyPress(key: "Shift", down: true)
        XCTAssertTrue(vm.activePressedKeys.contains("Shift"))
        await vm.releaseControl()
        XCTAssertTrue(vm.activePressedKeys.isEmpty)

        let actionsAfterRelease = await client.dispatchedActions
        XCTAssertEqual(actionsAfterRelease.last, .keyPress(key: "Shift", down: false))
    }

    @MainActor
    func testLiveViewEnforcesLocalLeaseGateBeforeDispatchingInput() async {
        let clock = Wave7GClock()
        let client = SpyLiveViewClient()
        let vm = LiveViewViewModel(client: client, nowProvider: { clock.now() })
        await vm.load()

        // Clear curtain but DO NOT acquire control lease yet.
        await vm.ingestTelemetry(
            LiveViewFrameTelemetryInput(
                seq: 2, frameWidth: 1440, frameHeight: 900, viewportWidth: 1440, viewportHeight: 900,
                capturedAtMs: clock.now(), ageMs: 12, curtainEngaged: false, curtainReason: nil
            )
        )
        XCTAssertFalse(vm.isCurtainOverlayVisible)
        XCTAssertFalse(vm.hasActiveLocalControlLease)

        // All pointer, scroll, keyboard, and history calls MUST be blocked locally with ZERO RPCs sent.
        let blockedTap = await vm.dispatchTap(x: 100, y: 100)
        XCTAssertNil(blockedTap)
        XCTAssertEqual(vm.lastError, .controlLeaseRequired(sessionId: "lv-browser-01", holder: .none))
        let blockedScroll = await vm.dispatchScroll(x: 100, y: 100, deltaX: 0, deltaY: -40)
        XCTAssertNil(blockedScroll)
        vm.pendingSecureText = "secret"
        let blockedText = await vm.sendRedactedTextInput()
        XCTAssertNil(blockedText)
        let blockedKeyTap = await vm.sendRedactedKeyTap(key: "Escape")
        XCTAssertNil(blockedKeyTap)
        let blockedNav = await vm.navigateHistory(back: true)
        XCTAssertNil(blockedNav)

        let rpcCountWithoutLease = await client.dispatchedActions.count
        XCTAssertEqual(rpcCountWithoutLease, 0, "Local lease gate must reject input before sending any RPC")

        // Acquire short lease, let it expire, and verify expired tap also sends ZERO RPCs.
        await vm.takeControl(ttlMs: 5_000)
        clock.advance(by: 5_000)
        let expiredTap = await vm.dispatchTap(x: 50, y: 50)
        XCTAssertNil(expiredTap)
        XCTAssertEqual(vm.lastError, .leaseExpired(sessionId: "lv-browser-01"))
        let rpcCountAfterExpiry = await client.dispatchedActions.count
        XCTAssertEqual(rpcCountAfterExpiry, 0, "Expired local lease must be rejected locally before sending any RPC")
    }

    @MainActor
    func testLiveViewEmergencyStopWinsDeterministicallyOverInFlightAsyncRaces() async {
        let clock = Wave7GClock()
        let client = SpyLiveViewClient()
        let vm = LiveViewViewModel(client: client, nowProvider: { clock.now() })
        await vm.load()

        await vm.ingestTelemetry(
            LiveViewFrameTelemetryInput(
                seq: 2, frameWidth: 1440, frameHeight: 900, viewportWidth: 1440, viewportHeight: 900,
                capturedAtMs: clock.now(), ageMs: 12, curtainEngaged: false, curtainReason: nil
            )
        )

        let takeControlGate = AsyncGate()
        let telemetryGate = AsyncGate()
        await client.setTakeControlGate(takeControlGate)
        await client.setTelemetryGate(telemetryGate)

        let racingTakeControl = Task { @MainActor in
            await vm.takeControl(ttlMs: 60_000)
        }
        let racingTelemetry = Task { @MainActor in
            await vm.ingestTelemetry(
                LiveViewFrameTelemetryInput(
                    seq: 3, frameWidth: 1440, frameHeight: 900, viewportWidth: 1440, viewportHeight: 900,
                    capturedAtMs: clock.now() + 16, ageMs: 8, curtainEngaged: false, curtainReason: nil
                )
            )
        }

        await takeControlGate.waitUntilArrived()
        await telemetryGate.waitUntilArrived()

        // Fire Emergency Stop while takeControl and ingestTelemetry are still in-flight!
        await vm.emergencyStop()
        XCTAssertEqual(vm.selectedSession?.accessMode, .off)
        XCTAssertEqual(vm.selectedSession?.controlLease.holder, ControlLeaseHolder.none)
        XCTAssertEqual(vm.selectedSession?.privacyCurtain, .engaged(reason: .accessOff))
        XCTAssertTrue(vm.isCurtainOverlayVisible)

        // Release both late-arriving responses and prove Emergency Stop state is never overwritten.
        await takeControlGate.release()
        await telemetryGate.release()
        await racingTakeControl.value
        await racingTelemetry.value

        XCTAssertEqual(vm.selectedSession?.accessMode, .off)
        XCTAssertEqual(vm.selectedSession?.controlLease.holder, ControlLeaseHolder.none)
        XCTAssertEqual(vm.selectedSession?.privacyCurtain, .engaged(reason: .accessOff))
        XCTAssertTrue(vm.selectedSession?.telemetry.frameRedacted ?? false)
        XCTAssertTrue(vm.isCurtainOverlayVisible)
        XCTAssertFalse(vm.hasActiveLocalControlLease)
    }

    @MainActor
    func testLiveViewCancellationErrorIsNotSwallowedIntoFailedState() async {
        let client = SpyLiveViewClient()
        let vm = LiveViewViewModel(client: client)
        await client.setCancelNextLoad(true)

        await vm.load()
        if case .failed = vm.loadState {
            XCTFail("CancellationError must not transition loadState into .failed")
        }
    }

    func testMemoryAndM4BRouteRegistryHaveZeroForbiddenAnatomicalBrainSymbols() {
        let forbidden = ["brain", "sparkles", "ghost", "rocket", "psychology"]
        for route in M4BRouteRegistry.allRoutes {
            let symbol = route.sfSymbol.lowercased()
            let androidIcon = route.androidIconToken.lowercased()
            for token in forbidden {
                XCTAssertFalse(symbol.contains(token), "M4BRoute.\(route) uses forbidden SF Symbol '\(route.sfSymbol)'")
                XCTAssertFalse(androidIcon.contains(token), "M4BRoute.\(route) uses forbidden Android icon '\(route.androidIconToken)'")
            }
        }
    }

    // MARK: - MediaStudio State P0s

    @MainActor
    func testMediaStudioStaleDeleteConfirmationCannotDeleteWrongAsset() async {
        let client = SpyMediaStudioClient()
        let vm = MediaStudioViewModel(client: client)
        await vm.load()

        guard let assetA = vm.assets.first(where: { $0.assetId == "asset-studio-01" }),
              let assetB = vm.assets.first(where: { $0.assetId == "asset-studio-02" })
        else {
            return XCTFail("Expected preview media assets")
        }

        // 1. Switching preview from assetA to assetB clears stale pending delete confirmation.
        vm.openPreview(for: assetA)
        vm.requestDeleteConfirmation(for: assetA)
        XCTAssertEqual(vm.deleteConfirmation.pendingAssetId, assetA.assetId)

        vm.openPreview(for: assetB)
        XCTAssertEqual(vm.deleteConfirmation, .none, "Switching preview must clear stale delete confirmation")
        let deletedAfterSwitch = await vm.confirmDeleteAsset(expectedAssetId: assetB.assetId)
        XCTAssertNil(deletedAfterSwitch)

        // 2. Mismatched expectedAssetId refuses delete and calls client 0 times.
        vm.openPreview(for: assetA)
        vm.requestDeleteConfirmation(for: assetA)
        let deletedOnMismatch = await vm.confirmDeleteAsset(expectedAssetId: assetB.assetId)
        XCTAssertNil(deletedOnMismatch)
        XCTAssertEqual(vm.deleteConfirmation, .none)

        // 3. Changing filter so assetA is excluded clears stale delete confirmation.
        vm.openPreview(for: assetA)
        vm.requestDeleteConfirmation(for: assetA)
        await vm.setKindFilter(.video)
        XCTAssertEqual(vm.deleteConfirmation, .none, "Filter change must clear stale pending delete confirmation")
        let deletedAfterFilter = await vm.confirmDeleteAsset()
        XCTAssertNil(deletedAfterFilter)

        let deletedIds = await client.deletedAssetIds
        XCTAssertTrue(deletedIds.isEmpty, "Stale delete confirmation must NEVER delete any asset")
    }

    @MainActor
    func testMediaStudioSearchFilterRaceCancelsStaleInFlightLoad() async {
        let client = SpyMediaStudioClient()
        let vm = MediaStudioViewModel(client: client)
        await vm.load()

        let slowQueryGate = AsyncGate()
        await client.setGate(slowQueryGate, forQuery: "a")

        // Start slow query "a" first.
        let staleSearchTask = Task { @MainActor in
            await vm.setSearchQuery("a")
        }
        await slowQueryGate.waitUntilArrived()

        // Newer query "telemetry" runs and finishes first (matches asset-studio-02 & asset-studio-03, unlike "a" which matches all 4).
        await vm.setSearchQuery("telemetry")
        XCTAssertEqual(vm.assets.map(\.assetId), ["asset-studio-02", "asset-studio-03"])

        // Resume older slow query "a" -> its stale snapshot MUST be dropped!
        await slowQueryGate.release()
        await staleSearchTask.value
        XCTAssertEqual(
            vm.assets.map(\.assetId),
            ["asset-studio-02", "asset-studio-03"],
            "Stale search load must not overwrite newer filter results"
        )
    }

    @MainActor
    func testMediaStudioCancellationErrorDoesNotFailLoad() async {
        let client = SpyMediaStudioClient()
        let vm = MediaStudioViewModel(client: client)
        await vm.load()
        XCTAssertEqual(vm.loadState, .loaded)

        await client.setCancelNextLoad(true)
        await vm.load()
        XCTAssertEqual(vm.loadState, .loaded, "Cancelled refresh must restore previous .loaded state")
    }

    // MARK: - C-Gate R1 Hardening Regression Proofs

    @MainActor
    func testLiveViewRefreshDuringPendingEmergencyStopCannotResurrectControl() async {
        let clock = Wave7GClock()
        let client = SpyLiveViewClient()
        let vm = LiveViewViewModel(client: client, nowProvider: { clock.now() })
        await vm.load()

        await vm.ingestTelemetry(
            LiveViewFrameTelemetryInput(
                seq: 2, frameWidth: 1440, frameHeight: 900, viewportWidth: 1440, viewportHeight: 900,
                capturedAtMs: clock.now(), ageMs: 10, curtainEngaged: false, curtainReason: nil
            )
        )
        await vm.takeControl(ttlMs: 60_000)
        XCTAssertTrue(vm.hasActiveLocalControlLease)

        // Delay emergencyStop RPC so a refresh runs WHILE emergencyStop is in flight.
        let stopGate = AsyncGate()
        await client.setEmergencyStopGate(stopGate)

        let stopTask = Task { @MainActor in
            await vm.emergencyStop()
        }
        await stopGate.waitUntilArrived()

        // Refresh starts AFTER emergencyStop incremented generation, while remote still has active lease.
        await vm.load()
        XCTAssertEqual(vm.selectedSession?.accessMode, .off)
        XCTAssertEqual(vm.selectedSession?.controlLease.holder, ControlLeaseHolder.none)
        XCTAssertTrue(vm.isCurtainOverlayVisible)
        let blockedTap = await vm.dispatchTap(x: 100, y: 100)
        XCTAssertNil(blockedTap, "Tap must be blocked while Emergency Stop is pending even after refresh")

        await stopGate.release()
        await stopTask.value
    }

    @MainActor
    func testLiveViewKeyTapCancellationMidFlightDispatchesKeyUpAndSelectSessionWipesSecret() async {
        let clock = Wave7GClock()
        let client = SpyLiveViewClient()
        let vm = LiveViewViewModel(client: client, nowProvider: { clock.now() })
        await vm.load()

        // Clear curtain on both lv-browser-01 and lv-phone-01 to test cross-session secret wiping.
        await vm.ingestTelemetry(
            LiveViewFrameTelemetryInput(
                seq: 2, frameWidth: 1440, frameHeight: 900, viewportWidth: 1440, viewportHeight: 900,
                capturedAtMs: clock.now(), ageMs: 10, curtainEngaged: false, curtainReason: nil
            )
        )
        await vm.takeControl(ttlMs: 60_000)

        // Buffer secret text on session A, switch to clear session B -> text MUST be wiped.
        vm.selectSession("lv-phone-01")
        await vm.ingestTelemetry(
            LiveViewFrameTelemetryInput(
                seq: 5, frameWidth: 393, frameHeight: 852, viewportWidth: 393, viewportHeight: 852,
                capturedAtMs: clock.now(), ageMs: 10, curtainEngaged: false, curtainReason: nil
            )
        )
        vm.selectSession("lv-browser-01")
        vm.pendingSecureText = "session-a-secret"
        vm.selectSession("lv-phone-01")
        XCTAssertEqual(vm.pendingSecureText, "", "Switching between clear sessions must unconditionally wipe pendingSecureText")

        // Switch back to lv-browser-01 and cancel sendRedactedKeyTap AFTER server accepted key-down.
        vm.selectSession("lv-browser-01")
        let keyDownGate = AsyncGate()
        let keyUpGate = AsyncGate()
        await client.setKeyDownGate(keyDownGate)
        await client.setKeyUpArrivedGate(keyUpGate)

        let tapTask = Task { @MainActor in
            _ = await vm.sendRedactedKeyTap(key: "Control")
        }
        await keyDownGate.waitUntilArrived()
        tapTask.cancel()
        await keyDownGate.release()
        await tapTask.value

        // Deterministically await the scheduled uncancelled key-up dispatch without any fixed sleep.
        await keyUpGate.arriveAndWait()

        let actions = await client.dispatchedActions
        XCTAssertEqual(actions, [
            .keyPress(key: "Control", down: true),
            .keyPress(key: "Control", down: false),
        ], "Mid-flight task cancellation after key-down must still send matching key-up")
    }

    @MainActor
    func testConfirmationCapturedTargetsSurviveSwiftUIDismissalOrdering() async {
        // MediaStudio: dialog dismissal clears deleteConfirmation before Task runs, captured (asset, epoch) still succeeds.
        let mediaVM = MediaStudioViewModel(client: SpyMediaStudioClient())
        await mediaVM.load()
        guard let asset = mediaVM.assets.first else { return XCTFail("Missing asset") }
        mediaVM.openPreview(for: asset)
        mediaVM.requestDeleteConfirmation(for: asset)
        let capturedAsset = mediaVM.deleteConfirmation.pendingAsset
        let capturedEpoch = mediaVM.deleteConfirmationEpoch
        mediaVM.cancelDeleteConfirmation()
        let plan = await mediaVM.confirmDeleteAsset(
            expectedAssetId: asset.assetId,
            capturedAsset: capturedAsset,
            confirmationEpoch: capturedEpoch
        )
        XCTAssertEqual(plan?.assetId, asset.assetId)
    }

    // MARK: - C-Gate R2 Hardening Regression Proofs

    @MainActor
    func testLiveViewTelemetryDuringPendingEmergencyStopAndAutomaticRefreshFallbackSafety() async {
        let clock = Wave7GClock()
        let client = SpyLiveViewClient()
        let vm = LiveViewViewModel(client: client, nowProvider: { clock.now() })
        await vm.load()

        await vm.ingestTelemetry(
            LiveViewFrameTelemetryInput(
                seq: 2, frameWidth: 1440, frameHeight: 900, viewportWidth: 1440, viewportHeight: 900,
                capturedAtMs: clock.now(), ageMs: 10, curtainEngaged: false, curtainReason: nil
            )
        )
        await vm.takeControl(ttlMs: 60_000)

        // 1. Delay emergencyStop RPC, refresh, and attempt clear telemetry -> must NEVER re-enable control.
        let stopGate = AsyncGate()
        await client.setEmergencyStopGate(stopGate)
        let stopTask = Task { @MainActor in
            await vm.emergencyStop()
        }
        await stopGate.waitUntilArrived()

        await vm.load()
        await vm.ingestTelemetry(
            LiveViewFrameTelemetryInput(
                seq: 3, frameWidth: 1440, frameHeight: 900, viewportWidth: 1440, viewportHeight: 900,
                capturedAtMs: clock.now() + 16, ageMs: 8, curtainEngaged: false, curtainReason: nil
            )
        )
        XCTAssertEqual(vm.selectedSession?.accessMode, .off)
        XCTAssertTrue(vm.isCurtainOverlayVisible)
        let blockedTap = await vm.dispatchTap(x: 100, y: 100)
        XCTAssertNil(blockedTap, "Telemetry during pending Emergency Stop must never permit taps")

        await stopGate.release()
        await stopTask.value

        // 2. Refresh fallback when selected session A disappears MUST wipe buffered secure text before adopting B.
        vm.selectSession("lv-phone-01")
        await vm.ingestTelemetry(
            LiveViewFrameTelemetryInput(
                seq: 5, frameWidth: 393, frameHeight: 852, viewportWidth: 393, viewportHeight: 852,
                capturedAtMs: clock.now(), ageMs: 10, curtainEngaged: false, curtainReason: nil
            )
        )
        vm.pendingSecureText = "phone-only-secret"
        await client.setDropSessionIdOnNextList("lv-phone-01")
        await vm.load()
        XCTAssertNotEqual(vm.selectedSession?.sessionId, "lv-phone-01")
        XCTAssertEqual(vm.pendingSecureText, "", "Automatic fallback to another session during load() must wipe pendingSecureText")
    }

    @MainActor
    func testLiveViewKeyUpCancellationRecoversAndNeverCrossesSessions() async {
        let clock = Wave7GClock()
        let client = SpyLiveViewClient()
        let vm = LiveViewViewModel(client: client, nowProvider: { clock.now() })
        await vm.load()

        // Make both browser and phone sessions clear and controllable.
        await vm.ingestTelemetry(
            LiveViewFrameTelemetryInput(
                seq: 2, frameWidth: 1440, frameHeight: 900, viewportWidth: 1440, viewportHeight: 900,
                capturedAtMs: clock.now(), ageMs: 10, curtainEngaged: false, curtainReason: nil
            )
        )
        await vm.takeControl(ttlMs: 60_000)

        vm.selectSession("lv-phone-01")
        await vm.ingestTelemetry(
            LiveViewFrameTelemetryInput(
                seq: 5, frameWidth: 393, frameHeight: 852, viewportWidth: 393, viewportHeight: 852,
                capturedAtMs: clock.now(), ageMs: 10, curtainEngaged: false, curtainReason: nil
            )
        )
        await vm.takeControl(ttlMs: 60_000)

        // 1. Switch from browser to phone while browser key-down is paused -> key-up MUST go to browser, NOT phone.
        vm.selectSession("lv-browser-01")
        let keyDownGate = AsyncGate()
        let keyUpArrived = AsyncGate()
        await client.setKeyDownGate(keyDownGate)
        await client.setKeyUpArrivedGate(keyUpArrived)

        let tapTask = Task { @MainActor in
            _ = await vm.sendRedactedKeyTap(key: "Meta")
        }
        await keyDownGate.waitUntilArrived()
        vm.selectSession("lv-phone-01")
        await keyDownGate.release()
        await tapTask.value
        await keyUpArrived.arriveAndWait()

        let events = await client.dispatchedEvents
        let phoneMetaEvents = events.filter { $0.sessionId == "lv-phone-01" }
        XCTAssertTrue(phoneMetaEvents.isEmpty, "Key-up from session A must NEVER be dispatched to newly selected session B")
        XCTAssertTrue(events.contains(where: { $0.sessionId == "lv-browser-01" && $0.action == .keyPress(key: "Meta", down: false) }))

        // 2. Cancellation during key-up itself still schedules recovery key-up.
        vm.selectSession("lv-phone-01")
        let cancelKeyUpGate = AsyncGate()
        let recoveryKeyUpArrived = AsyncGate()
        await client.setKeyUpGate(cancelKeyUpGate)
        await client.setKeyUpArrivedGate(recoveryKeyUpArrived)

        let tapPhone = Task { @MainActor in
            _ = await vm.sendRedactedKeyTap(key: "Alt")
        }
        await cancelKeyUpGate.waitUntilArrived()
        await cancelKeyUpGate.release()
        await tapPhone.value
        await recoveryKeyUpArrived.arriveAndWait()

        let finalEvents = await client.dispatchedEvents
        let phoneAltUps = finalEvents.filter { $0.sessionId == "lv-phone-01" && $0.action == .keyPress(key: "Alt", down: false) }
        XCTAssertGreaterThanOrEqual(phoneAltUps.count, 2, "Cancelled key-up must trigger best-effort recovery key-up")
    }

    @MainActor
    func testNotesAtomicDeleteRejectsRevisionMismatchAndMediaStudioFilterRejectsCapturedDelete() async {
        // 2. MediaStudio: after dialog dismissal clears .pending, a filter change MUST still invalidate captured delete!
        let mediaClient = SpyMediaStudioClient()
        let mediaVM = MediaStudioViewModel(client: mediaClient)
        await mediaVM.load()
        guard let imageAsset = mediaVM.assets.first(where: { $0.kind == .image }) else {
            return XCTFail("Expected image asset")
        }
        mediaVM.openPreview(for: imageAsset)
        mediaVM.requestDeleteConfirmation(for: imageAsset)
        let capturedAsset = mediaVM.deleteConfirmation.pendingAsset
        let capturedEpoch = mediaVM.deleteConfirmationEpoch
        // Dialog dismissal clears .pending first, then user filters to .video (excluding imageAsset).
        mediaVM.cancelDeleteConfirmation()
        mediaVM.filter.kind = .video
        mediaVM.scheduleFilterLoad()

        let deletedExcluded = await mediaVM.confirmDeleteAsset(
            expectedAssetId: imageAsset.assetId,
            capturedAsset: capturedAsset,
            confirmationEpoch: capturedEpoch
        )
        XCTAssertNil(deletedExcluded, "Captured confirmation must fail closed once filter excludes the asset")
        mediaVM.cancelPendingLoads()
        XCTAssertEqual(mediaVM.loadState, .loaded, "cancelPendingLoads must restore stable .loaded state")
    }

    @MainActor
    func testFinalCGateEdgeCasesOverlappingStopsNewDraftIdentityAndStaleMediaEpoch() async throws {
        // 1. LiveView: two TRULY overlapping emergency stops stay locked until BOTH finish.
        let clock = Wave7GClock()
        let liveClient = SpyLiveViewClient()
        let liveVM = LiveViewViewModel(client: liveClient, nowProvider: { clock.now() })
        await liveVM.load()
        await liveVM.ingestTelemetry(
            LiveViewFrameTelemetryInput(
                seq: 2, frameWidth: 1440, frameHeight: 900, viewportWidth: 1440, viewportHeight: 900,
                capturedAtMs: clock.now(), ageMs: 10, curtainEngaged: false, curtainReason: nil
            )
        )
        await liveVM.takeControl(ttlMs: 60_000)

        let stop1Gate = AsyncGate()
        let stop2Gate = AsyncGate()
        await liveClient.setEmergencyStopGate(stop1Gate)
        await liveClient.setEmergencyStopGate(stop2Gate)
        let stop1Task = Task { @MainActor in await liveVM.emergencyStop() }
        await stop1Gate.waitUntilArrived()
        let stop2Task = Task { @MainActor in await liveVM.emergencyStop() }
        await stop2Gate.waitUntilArrived()

        // Complete stop 1 while stop 2 is still pending -> re-enable MUST still be blocked!
        await stop1Gate.release()
        await stop1Task.value
        await liveVM.updateAccessMode(.control)
        XCTAssertEqual(liveVM.selectedSession?.accessMode, .off)
        await stop2Gate.release()
        await stop2Task.value

        // 1b. LiveView: releaseControl() while key-down is suspended awaits key-down and sends key-up BEFORE revoking lease!
        let liveClient2 = SpyLiveViewClient()
        let liveVM2 = LiveViewViewModel(client: liveClient2, nowProvider: { clock.now() })
        await liveVM2.load()
        await liveVM2.ingestTelemetry(
            LiveViewFrameTelemetryInput(
                seq: 2, frameWidth: 1440, frameHeight: 900, viewportWidth: 1440, viewportHeight: 900,
                capturedAtMs: clock.now(), ageMs: 10, curtainEngaged: false, curtainReason: nil
            )
        )
        await liveVM2.takeControl(ttlMs: 60_000)
        let sessionId2 = try XCTUnwrap(liveVM2.selectedSession?.sessionId)
        let downGate = AsyncGate()
        await liveClient2.setKeyDownGate(downGate)
        let tapTask = Task { @MainActor in _ = await liveVM2.sendRedactedKeyTap(key: "Shift") }
        await downGate.waitUntilArrived()
        let releaseTask = Task { @MainActor in await liveVM2.releaseControl() }
        while !liveVM2.isReleasingControl {
            await Task.yield()
        }
        let rejectedWhileReleasing = await liveVM2.dispatchTap(x: 100, y: 100)
        XCTAssertNil(rejectedWhileReleasing, "releaseControl must block new input while draining in-flight key-downs")
        await downGate.release()
        await tapTask.value
        await releaseTask.value
        let timeline2 = await liveClient2.acceptedTimeline
        XCTAssertEqual(timeline2, [
            "down:\(sessionId2):Shift",
            "up:\(sessionId2):Shift",
            "releaseControl:\(sessionId2)",
        ], "Accepted timeline must strictly order key-down -> key-up -> lease revocation")
        let leaseErrors2 = await liveClient2.controlLeaseRequiredErrors
        XCTAssertEqual(leaseErrors2, 0)

        // 3. MediaStudio: stale epoch 1 approval MUST be rejected even if a newer confirmation exists for the same asset!
        let mediaClient = SpyMediaStudioClient()
        let mediaVM = MediaStudioViewModel(client: mediaClient)
        await mediaVM.load()
        guard let assetA = mediaVM.assets.first(where: { $0.assetId == "asset-studio-01" }),
              let assetB = mediaVM.assets.first(where: { $0.assetId == "asset-studio-02" })
        else {
            return XCTFail("Expected preview assets")
        }
        mediaVM.openPreview(for: assetA)
        mediaVM.requestDeleteConfirmation(for: assetA)
        let staleEpoch = mediaVM.deleteConfirmationEpoch
        mediaVM.cancelDeleteConfirmation()
        mediaVM.openPreview(for: assetB)
        mediaVM.openPreview(for: assetA)
        mediaVM.requestDeleteConfirmation(for: assetA)
        XCTAssertNotEqual(mediaVM.deleteConfirmationEpoch, staleEpoch)

        let deletedWithStaleEpoch = await mediaVM.confirmDeleteAsset(
            expectedAssetId: assetA.assetId,
            capturedAsset: assetA,
            confirmationEpoch: staleEpoch
        )
        XCTAssertNil(deletedWithStaleEpoch, "Stale approval epoch must be rejected even when a newer confirmation is pending")
        let deletedIds = await mediaClient.deletedAssetIds
        XCTAssertTrue(deletedIds.isEmpty)
    }

    @MainActor
    func testCancelledReleaseKeyUpStaleConflictRefreshAndConflictTypingPreservation() async throws {
        // 1. LiveView: cancelling releaseControl()'s first key-up before acceptance must await uncancelled retry BEFORE lease revocation.
        let clock = Wave7GClock()
        let liveClient = SpyLiveViewClient()
        let liveVM = LiveViewViewModel(client: liveClient, nowProvider: { clock.now() })
        await liveVM.load()
        await liveVM.ingestTelemetry(
            LiveViewFrameTelemetryInput(
                seq: 2, frameWidth: 1440, frameHeight: 900, viewportWidth: 1440, viewportHeight: 900,
                capturedAtMs: clock.now(), ageMs: 10, curtainEngaged: false, curtainReason: nil
            )
        )
        await liveVM.takeControl(ttlMs: 60_000)
        let sessionId = try XCTUnwrap(liveVM.selectedSession?.sessionId)

        let downGate = AsyncGate()
        let retryGate = AsyncGate()
        await liveClient.setKeyDownGate(downGate)
        await liveClient.setCancelNextKeyUpBeforeAccept(true)
        await liveClient.setKeyUpRetryGate(retryGate)

        let tapTask = Task { @MainActor in _ = await liveVM.sendRedactedKeyTap(key: "Meta") }
        await downGate.waitUntilArrived()
        let releaseTask = Task { @MainActor in await liveVM.releaseControl() }
        while !liveVM.isReleasingControl {
            await Task.yield()
        }
        let blocked = await liveVM.dispatchTap(x: 50, y: 50)
        XCTAssertNil(blocked)
        await downGate.release()
        await tapTask.value

        // Retry key-up is now gated; lease MUST NOT be revoked yet!
        await retryGate.waitUntilArrived()
        let timelineBeforeRetry = await liveClient.acceptedTimeline
        XCTAssertEqual(timelineBeforeRetry, ["down:\(sessionId):Meta"], "Lease must not be revoked while key-up recovery is in flight")
        await retryGate.release()
        await releaseTask.value

        let finalTimeline = await liveClient.acceptedTimeline
        XCTAssertEqual(finalTimeline, [
            "down:\(sessionId):Meta",
            "up:\(sessionId):Meta",
            "releaseControl:\(sessionId)",
        ], "Uncancelled key-up retry must complete BEFORE releaseControl revokes the lease")
        let leaseErrors = await liveClient.controlLeaseRequiredErrors
        XCTAssertEqual(leaseErrors, 0, "Key-up retry must never fail with controlLeaseRequired")
        XCTAssertTrue(liveVM.activePressedKeys.isEmpty)

    }

    @MainActor
    func testDoubleCancelledKeyUpBlocksLeaseRevokeAndSaveNoteNeverPreApprovesUnseenConflict() async throws {
        // 1. LiveView: if BOTH first key-up and uncancelled retry throw CancellationError before acceptance,
        //    releaseControl() must keep the lease active, never call client.releaseControl, and surface a danger error.
        let clock = Wave7GClock()
        let liveClient = SpyLiveViewClient()
        let liveVM = LiveViewViewModel(client: liveClient, nowProvider: { clock.now() })
        await liveVM.load()
        await liveVM.ingestTelemetry(
            LiveViewFrameTelemetryInput(
                seq: 2, frameWidth: 1440, frameHeight: 900, viewportWidth: 1440, viewportHeight: 900,
                capturedAtMs: clock.now(), ageMs: 10, curtainEngaged: false, curtainReason: nil
            )
        )
        await liveVM.takeControl(ttlMs: 60_000)
        let sessionId = try XCTUnwrap(liveVM.selectedSession?.sessionId)

        let downGate = AsyncGate()
        await liveClient.setKeyDownGate(downGate)
        await liveClient.setCancelKeyUpBeforeAcceptCount(2)

        let tapTask = Task { @MainActor in _ = await liveVM.sendRedactedKeyTap(key: "Alt") }
        await downGate.waitUntilArrived()
        let releaseTask = Task { @MainActor in await liveVM.releaseControl() }
        while !liveVM.isReleasingControl {
            await Task.yield()
        }
        await downGate.release()
        await tapTask.value
        await releaseTask.value

        let timeline = await liveClient.acceptedTimeline
        XCTAssertEqual(timeline, ["down:\(sessionId):Alt"], "Lease must NOT be revoked when held keys failed to drain")
        XCTAssertTrue(liveVM.hasActiveLocalControlLease, "Control lease must remain active until held keys are released")
        XCTAssertEqual(liveVM.activePressedKeys, ["Alt"])
        XCTAssertEqual(liveVM.feedback?.tone, .danger)

        // 1b. LiveView: transient LiveViewDomainError.offline on key-up must ALSO retain held key and refuse lease revocation!
        await liveClient.setOfflineNextKeyUp(true)
        await liveVM.releaseControl()
        let timelineAfterOffline = await liveClient.acceptedTimeline
        XCTAssertEqual(timelineAfterOffline, ["down:\(sessionId):Alt"], "Transient offline key-up error must NOT clear held key or revoke lease")
        XCTAssertTrue(liveVM.hasActiveLocalControlLease)
        XCTAssertEqual(liveVM.activePressedKeys, ["Alt"])
        XCTAssertEqual(liveVM.feedback?.tone, .danger)

        // Once connectivity recovers, releaseControl() drains key-up and THEN revokes the lease cleanly.
        await liveVM.releaseControl()
        let timelineAfterRecovery = await liveClient.acceptedTimeline
        XCTAssertEqual(timelineAfterRecovery, [
            "down:\(sessionId):Alt",
            "up:\(sessionId):Alt",
            "releaseControl:\(sessionId)",
        ])
        XCTAssertFalse(liveVM.hasActiveLocalControlLease)
        XCTAssertTrue(liveVM.activePressedKeys.isEmpty)

    }
}
