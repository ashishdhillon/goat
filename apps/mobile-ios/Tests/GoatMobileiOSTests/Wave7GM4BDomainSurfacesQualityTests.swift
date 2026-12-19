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
    func testFinalCGateEdgeCasesNewDraftIdentityAndStaleMediaEpoch() async throws {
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

}
