import Foundation
import XCTest
@testable import GoatMobileiOSCore

private final class MediaStudioTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var currentMs: UInt64

    init(startMs: UInt64 = 1_765_001_000_000) {
        self.currentMs = startMs
    }

    func now() -> UInt64 {
        lock.withLock { currentMs }
    }

    func advance(by deltaMs: UInt64) {
        lock.withLock { currentMs &+= deltaMs }
    }
}

final class M4BMediaStudioTests: XCTestCase {
    // MARK: - Media Studio Tests

    @MainActor
    func testMediaStudioGalleryFilteringAndPreviewSheetLifecycle() async {
        let clock = MediaStudioTestClock()
        let client = PreviewMediaStudioClient()
        let vm = MediaStudioViewModel(client: client, nowProvider: { clock.now() })

        await vm.load()
        XCTAssertEqual(vm.loadState, .loaded)
        XCTAssertEqual(vm.assets.count, 4)

        await vm.setKindFilter(.video)
        XCTAssertEqual(vm.filteredAssets.map(\.assetId), ["asset-studio-02"])

        await vm.setKindFilter(nil)
        await vm.setSourceFilter(.uploaded)
        XCTAssertEqual(vm.filteredAssets.map(\.assetId), ["asset-studio-03", "asset-studio-04"])

        await vm.setSearchQuery("telemetry")
        XCTAssertEqual(vm.filteredAssets.map(\.assetId), ["asset-studio-03"])

        await vm.clearFilters()
        XCTAssertEqual(vm.filteredAssets.count, 4)

        let target = vm.assets[0]
        vm.openPreview(for: target)
        XCTAssertEqual(vm.selectedAssetForPreview?.assetId, target.assetId)
        vm.closePreview()
        XCTAssertNil(vm.selectedAssetForPreview)
    }

    @MainActor
    func testMediaStudioPromptAspectValidationAndMonotonicJobTransitions() async {
        let clock = MediaStudioTestClock()
        let client = PreviewMediaStudioClient(jobs: [])
        let vm = MediaStudioViewModel(client: client, nowProvider: { clock.now() })
        await vm.load()

        // Empty prompt rejected
        vm.generationDraft.prompt = "   "
        let emptyResult = await vm.enqueueGeneration()
        XCTAssertNil(emptyResult)
        if case .invalidPrompt? = vm.lastError {} else {
            XCTFail("Expected invalidPrompt error for empty prompt")
        }

        // Prompt exceeding MAX_MEDIA_PROMPT_CHARS rejected
        vm.generationDraft.prompt = String(repeating: "a", count: MAX_MEDIA_PROMPT_CHARS + 1)
        let tooLongResult = await vm.enqueueGeneration()
        XCTAssertNil(tooLongResult)
        if case .invalidPrompt? = vm.lastError {} else {
            XCTFail("Expected invalidPrompt error for oversized prompt")
        }

        // Invalid aspect ratios rejected
        vm.generationDraft.prompt = "Clean recessed studio enclosure"
        for invalidAspect in ["0:9", "65:1", "16x9", "16:9:1", ""] {
            vm.generationDraft.aspectRatio = invalidAspect
            let bad = await vm.enqueueGeneration()
            XCTAssertNil(bad)
            XCTAssertEqual(vm.lastError, .invalidAspectRatio(aspect: invalidAspect))
        }

        // Valid enqueue + monotonic progress + terminal immutability
        vm.generationDraft.aspectRatio = "16:9"
        guard let queued = await vm.enqueueGeneration() else {
            return XCTFail("Expected valid generation job to enqueue")
        }
        XCTAssertEqual(queued.status, .queued)
        XCTAssertEqual(queued.progressPercent, 0)
        XCTAssertEqual(queued.createdAtMs, clock.now())

        clock.advance(by: 1_500)
        let running40 = await vm.updateJobProgress(jobId: queued.jobId, nextStatus: .running, progressPercent: 40)
        XCTAssertEqual(running40?.status, .running)
        XCTAssertEqual(running40?.progressPercent, 40)

        // Regressive progress while running is rejected
        let regressive = await vm.updateJobProgress(jobId: queued.jobId, nextStatus: .running, progressPercent: 25)
        XCTAssertNil(regressive)
        XCTAssertEqual(vm.lastError, .invalidProgress(percent: 25))

        // Out-of-bounds progress rejected
        let overflow = await vm.updateJobProgress(jobId: queued.jobId, nextStatus: .running, progressPercent: 101)
        XCTAssertNil(overflow)
        XCTAssertEqual(vm.lastError, .invalidProgress(percent: 101))

        // Complete sets progress to 100 and freezes terminal state
        clock.advance(by: 2_000)
        let completed = await vm.updateJobProgress(
            jobId: queued.jobId,
            nextStatus: .completed,
            progressPercent: 95,
            outputAssetId: "asset-new-01"
        )
        XCTAssertEqual(completed?.status, .completed)
        XCTAssertEqual(completed?.progressPercent, 100)
        XCTAssertEqual(completed?.outputAssetId, "asset-new-01")
        XCTAssertTrue(vm.activeJobs.isEmpty)

        // Terminal immutability: cannot transition back to running or cancelled
        let illegalAfterComplete = await vm.updateJobProgress(jobId: queued.jobId, nextStatus: .running, progressPercent: 100)
        XCTAssertNil(illegalAfterComplete)
        XCTAssertEqual(
            vm.lastError,
            .invalidTransition(jobId: queued.jobId, from: .completed, to: .running)
        )
    }

    @MainActor
    func testMediaStudioExportDeleteConfirmationCacheEvictionAndOffline() async {
        let clock = MediaStudioTestClock()
        let client = PreviewMediaStudioClient()
        let vm = MediaStudioViewModel(client: client, nowProvider: { clock.now() })
        await vm.load()

        let initialCacheCount = vm.cacheStats.entryCount
        let initialCacheBytes = vm.cacheStats.totalBytes
        XCTAssertEqual(initialCacheCount, 4)
        XCTAssertGreaterThan(initialCacheBytes, 0)

        guard let target = vm.assets.first(where: { $0.assetId == "asset-studio-01" }) else {
            return XCTFail("Missing asset-studio-01")
        }
        vm.openPreview(for: target)

        // Export success
        let exported = await vm.exportAsset(assetId: target.assetId, destination: "Photos Library")
        XCTAssertEqual(exported?.exportState, .exported(destination: "Photos Library"))
        XCTAssertEqual(vm.selectedAssetForPreview?.exportState, .exported(destination: "Photos Library"))

        // Export failure feedback
        await client.setForcedExportFailure(reason: "Disk full")
        let failedExport = await vm.exportAsset(assetId: target.assetId, destination: "Files")
        XCTAssertEqual(failedExport?.exportState, .failed(reason: "Disk full"))
        await client.setForcedExportFailure(reason: nil)

        // Delete requires explicit confirmation; cancel preserves asset
        vm.requestDeleteConfirmation(for: target)
        XCTAssertEqual(vm.deleteConfirmation.pendingAsset?.assetId, target.assetId)
        vm.cancelDeleteConfirmation()
        XCTAssertEqual(vm.deleteConfirmation, .none)
        XCTAssertTrue(vm.assets.contains(where: { $0.assetId == target.assetId }))

        // Confirm delete removes asset, closes preview, and evicts local preview cache entry
        vm.requestDeleteConfirmation(for: target)
        guard let deletePlan = await vm.confirmDeleteAsset() else {
            return XCTFail("Expected MediaDeletePlan on confirmed delete")
        }
        XCTAssertEqual(deletePlan.assetId, target.assetId)
        XCTAssertEqual(deletePlan.evictedLocalPath, "previews/asset-studio-01.thumb")
        XCTAssertNil(vm.selectedAssetForPreview)
        XCTAssertFalse(vm.assets.contains(where: { $0.assetId == target.assetId }))
        XCTAssertEqual(vm.cacheStats.entryCount, initialCacheCount - 1)
        XCTAssertLessThan(vm.cacheStats.totalBytes, initialCacheBytes)

        // Offline handling
        let offlineClient = PreviewMediaStudioClient(isOffline: true)
        let offlineVM = MediaStudioViewModel(client: offlineClient, nowProvider: { clock.now() })
        await offlineVM.load()
        if case .offline = offlineVM.loadState {} else {
            XCTFail("Expected offline load state")
        }
        if case .offline? = offlineVM.lastError {} else {
            XCTFail("Expected MediaStudioDomainError.offline")
        }
    }

    // MARK: - Live View Tests
}
