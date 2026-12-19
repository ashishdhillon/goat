import Foundation
import XCTest
@testable import GoatMobileiOSCore

private final class MediaLiveViewTestClock: @unchecked Sendable {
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

final class M4BMediaStudioAndLiveViewTests: XCTestCase {
    // MARK: - Media Studio Tests

    @MainActor
    func testMediaStudioRNFiltersAndViewerLifecycle() async {
        let clock = MediaLiveViewTestClock()
        let client = PreviewMediaStudioClient()
        let vm = MediaStudioViewModel(client: client, nowProvider: { Int64(clock.now()) })

        await vm.loadInitial()
        XCTAssertEqual(vm.status, .ready)
        XCTAssertEqual(vm.items.count, 4)

        vm.setFilter(.videos)
        await vm.refresh()
        XCTAssertEqual(vm.items.map(\.id), ["media-04"])

        vm.setFilter(.saved)
        await vm.refresh()
        XCTAssertEqual(Set(vm.items.map(\.id)), Set(["media-01", "media-03"]))

        vm.setFilter(.images)
        await vm.refresh()
        XCTAssertEqual(vm.items.count, 3)

        vm.setFilter(.all)
        await vm.refresh()
        XCTAssertEqual(vm.items.count, 4)

        let target = vm.items[0]
        vm.handleTileTap(target)
        XCTAssertEqual(vm.viewerItemId, target.id)
        vm.applyEditFromViewer(target)
        XCTAssertNil(vm.viewerItemId)
        XCTAssertEqual(vm.draft.mode, .edit)
        XCTAssertEqual(vm.draft.references.first?.itemId, target.id)
    }

    @MainActor
    func testMediaStudioInlinePromptValidationAndGeneration() async {
        let clock = MediaLiveViewTestClock()
        let client = PreviewMediaStudioClient(items: [])
        let vm = MediaStudioViewModel(client: client, nowProvider: { Int64(clock.now()) })
        await vm.loadInitial()
        XCTAssertEqual(vm.status, .ready)
        XCTAssertTrue(vm.items.isEmpty)

        // Empty prompt rejected without showing an error hint
        vm.draft.prompt = "   "
        XCTAssertEqual(vm.submitGeneration(), .failure(.emptyPrompt))
        XCTAssertNil(vm.capsuleHint)

        // Edit mode without reference image shows "Pick an image"
        vm.draft = MediaStudioLogic.withMode(draft: vm.draft, mode: .edit)
        vm.draft.prompt = "Add warm lighting"
        XCTAssertEqual(vm.submitGeneration(), .failure(.needsSource))
        XCTAssertEqual(vm.capsuleHint, "Pick an image")

        // Valid image generation creates a library item
        vm.draft = MediaStudioLogic.withMode(draft: vm.draft, mode: .image)
        vm.draft.prompt = "Quiet landscape"
        if case .ok(let request, let count) = vm.submitGeneration() {
            XCTAssertEqual(request.operation, .generateImage)
            XCTAssertEqual(count, 1)
        } else {
            XCTFail("Expected valid image generation request")
        }
        await vm.awaitPendingGenerations()
        XCTAssertNotNil(vm.lastCreatedId)
        XCTAssertEqual(vm.items.count, 1)
    }

    @MainActor
    func testMediaStudioFavoriteDeleteAndOfflineStates() async {
        let clock = MediaLiveViewTestClock()
        let client = PreviewMediaStudioClient()
        let vm = MediaStudioViewModel(client: client, nowProvider: { Int64(clock.now()) })
        await vm.loadInitial()

        guard let target = vm.items.first(where: { $0.id == "media-02" }) else {
            return XCTFail("Missing media-02")
        }
        XCTAssertFalse(target.saved)
        await vm.toggleSaved(itemId: target.id)
        XCTAssertEqual(vm.item(withId: target.id)?.saved, true)

        await vm.remove(itemId: target.id)
        XCTAssertNil(vm.item(withId: target.id))

        let offlineClient = PreviewMediaStudioClient(isOffline: true)
        let offlineVM = MediaStudioViewModel(client: offlineClient, nowProvider: { Int64(clock.now()) })
        await offlineVM.loadInitial()
        XCTAssertEqual(offlineVM.status, .error)
        XCTAssertNotNil(offlineVM.errorMessage)
    }

    // MARK: - Live View Tests

    @MainActor
    func testLiveViewFailClosedCurtainDefaultsAndBlocksControlAndInput() async throws {
        let clock = MediaLiveViewTestClock()
        let client = PreviewLiveViewClient()

        // Newly opened session ALWAYS defaults fail-closed to awaitingVerification + frameRedacted
        let opened = try await client.openSession(
            sessionId: "lv-fresh-01",
            targetKind: .browserTab,
            targetId: "tab:new",
            accessMode: .control
        )
        XCTAssertEqual(opened.privacyCurtain, .engaged(reason: .awaitingVerification))
        XCTAssertTrue(opened.telemetry.frameRedacted)

        let vm = LiveViewViewModel(client: client, nowProvider: { clock.now() })
        await vm.load()
        XCTAssertEqual(vm.loadState, .loaded)
        XCTAssertEqual(vm.selectedSession?.sessionId, "lv-browser-01")
        XCTAssertTrue(vm.isCurtainOverlayVisible)
        XCTAssertEqual(vm.activeCurtainReason, .awaitingVerification)

        // Curtain blocks takeControl & tap input
        await vm.takeControl()
        XCTAssertEqual(
            vm.lastError,
            .privacyCurtainActive(sessionId: "lv-browser-01", reason: .awaitingVerification)
        )
        XCTAssertFalse(vm.hasActiveLocalControlLease)

        let blockedTap = await vm.dispatchTap(x: 100, y: 100)
        XCTAssertNil(blockedTap)
        XCTAssertEqual(
            vm.lastError,
            .privacyCurtainActive(sessionId: "lv-browser-01", reason: .awaitingVerification)
        )
    }

    @MainActor
    func testLiveViewClearCurtainLeaseClampingAndLeaseExpiry() async {
        let clock = MediaLiveViewTestClock(startMs: 1_765_002_000_000)
        let client = PreviewLiveViewClient()
        let vm = LiveViewViewModel(client: client, nowProvider: { clock.now() })
        await vm.load()

        // Clear curtain via verified frame telemetry -> overlay hides
        await vm.ingestTelemetry(
            LiveViewFrameTelemetryInput(
                seq: 2,
                frameWidth: 1440,
                frameHeight: 900,
                viewportWidth: 1440,
                viewportHeight: 900,
                capturedAtMs: clock.now(),
                ageMs: 14,
                curtainEngaged: false,
                curtainReason: nil
            )
        )
        XCTAssertFalse(vm.isCurtainOverlayVisible)

        // Acquire control lease with 30s TTL
        await vm.takeControl(ttlMs: 30_000)
        XCTAssertTrue(vm.hasActiveLocalControlLease)
        XCTAssertEqual(vm.selectedSession?.controlLease.holder, .localOperator)
        XCTAssertEqual(vm.leaseRemainingSeconds, 30)

        // Clamped tap coordinates outside [0, 1440] x [0, 900]
        guard let clampedTap = await vm.dispatchTap(x: 2_500.0, y: -40.0) else {
            return XCTFail("Expected clamped tap result")
        }
        XCTAssertTrue(clampedTap.wasClamped)
        XCTAssertEqual(clampedTap.clampedAction, .tap(x: 1_440.0, y: 0.0))

        // Clamped scroll deltas exceeding +/- 4096.0
        guard let clampedScroll = await vm.dispatchScroll(x: 500.0, y: 400.0, deltaX: 9_999.0, deltaY: -8_000.0) else {
            return XCTFail("Expected clamped scroll result")
        }
        XCTAssertTrue(clampedScroll.wasClamped)
        XCTAssertEqual(
            clampedScroll.clampedAction,
            .scroll(x: 500.0, y: 400.0, deltaX: MAX_LIVE_VIEW_SCROLL_DELTA, deltaY: -MAX_LIVE_VIEW_SCROLL_DELTA)
        )

        // Advance deterministic clock to lease expiry -> input rejected and lease revoked
        clock.advance(by: 30_000)
        let expiredResult = await vm.dispatchTap(x: 100.0, y: 100.0)
        XCTAssertNil(expiredResult)
        XCTAssertEqual(vm.lastError, .leaseExpired(sessionId: "lv-browser-01"))
        XCTAssertEqual(vm.selectedSession?.controlLease.holder, ControlLeaseHolder.none)
        XCTAssertFalse(vm.hasActiveLocalControlLease)
    }

    @MainActor
    func testLiveViewEmergencyStopRedactedKeystrokesAndBrowserOnlyHistoryGuard() async {
        let clock = MediaLiveViewTestClock(startMs: 1_765_003_000_000)
        let client = PreviewLiveViewClient()
        let vm = LiveViewViewModel(client: client, nowProvider: { clock.now() })
        await vm.load()

        // Verify direct action redaction for both description and debugDescription
        let secret = "s3cr3t-pass"
        let textAction = LiveViewInputAction.textInput(text: secret)
        XCTAssertEqual(String(describing: textAction), "TextInput { text: <11 bytes> }")
        XCTAssertEqual(String(reflecting: textAction), "TextInput { text: <11 bytes> }")
        XCTAssertFalse(String(describing: textAction).contains(secret))
        XCTAssertFalse(String(reflecting: textAction).contains(secret))

        let keyAction = LiveViewInputAction.keyPress(key: secret, down: true)
        XCTAssertEqual(String(describing: keyAction), "KeyPress { key: <redacted>, down: true }")
        XCTAssertEqual(String(reflecting: keyAction), "KeyPress { key: <redacted>, down: true }")
        XCTAssertFalse(String(describing: keyAction).contains(secret))
        XCTAssertFalse(String(reflecting: keyAction).contains(secret))

        // Clear curtain alone preserves frameRedacted=true until a verified clear frame arrives (fail-closed)
        await vm.updatePrivacyCurtain(.clear)
        XCTAssertTrue(vm.selectedSession?.telemetry.frameRedacted ?? false)
        XCTAssertTrue(vm.isCurtainOverlayVisible)

        // Verified clear frame lifts frameRedacted and hides overlay
        await vm.ingestTelemetry(
            LiveViewFrameTelemetryInput(
                seq: 2,
                frameWidth: 1440,
                frameHeight: 900,
                viewportWidth: 1440,
                viewportHeight: 900,
                capturedAtMs: clock.now(),
                ageMs: 14,
                curtainEngaged: false,
                curtainReason: nil
            )
        )
        XCTAssertFalse(vm.isCurtainOverlayVisible)
        await vm.takeControl(ttlMs: 60_000)
        XCTAssertTrue(vm.hasActiveLocalControlLease)

        // Browser tab allows history navigation
        let navResult = await vm.navigateHistory(back: true)
        XCTAssertEqual(navResult?.clampedAction, .historyNavigate(back: true))

        // Send redacted text input & key press: wipes buffer and NEVER retains plaintext on ViewModel
        vm.pendingSecureText = secret
        guard let validatedText = await vm.sendRedactedTextInput() else {
            return XCTFail("Expected redacted text input to succeed")
        }
        XCTAssertEqual(vm.pendingSecureText, "")
        XCTAssertNil(vm.lastValidatedInput)
        XCTAssertEqual(vm.keystrokeState.dispatchedCount, 1)
        XCTAssertEqual(vm.keystrokeState.lastPayloadByteCount, secret.utf8.count)
        XCTAssertEqual(vm.keystrokeState.lastDispatchedAtMs, clock.now())
        XCTAssertEqual(vm.keystrokeState.confirmationLabel, "Sent 11 bytes redacted")
        XCTAssertFalse(String(describing: validatedText).contains(secret))
        XCTAssertFalse(String(reflecting: validatedText).contains(secret))
        XCTAssertFalse(String(describing: vm.keystrokeState).contains(secret))
        XCTAssertFalse(String(reflecting: vm.keystrokeState).contains(secret))
        XCTAssertFalse((vm.feedback?.message ?? "").contains(secret))

        let validatedKey = await vm.sendRedactedKeyPress(key: secret, down: true)
        XCTAssertNotNil(validatedKey)
        XCTAssertNil(vm.lastValidatedInput)
        XCTAssertFalse(String(describing: validatedKey!).contains(secret))

        // Engaging privacy curtain wipes pending secure text immediately
        vm.pendingSecureText = secret
        await vm.updatePrivacyCurtain(.engaged(reason: .secureField))
        XCTAssertEqual(vm.pendingSecureText, "")
        XCTAssertNil(vm.lastValidatedInput)
        XCTAssertTrue(vm.isCurtainOverlayVisible)

        // Emergency stop revokes lease, forces accessMode = .off, engages .accessOff curtain, and wipes pending text + input
        await vm.ingestTelemetry(
            LiveViewFrameTelemetryInput(
                seq: 3,
                frameWidth: 1440,
                frameHeight: 900,
                viewportWidth: 1440,
                viewportHeight: 900,
                capturedAtMs: clock.now(),
                ageMs: 12,
                curtainEngaged: false,
                curtainReason: nil
            )
        )
        await vm.takeControl(ttlMs: 60_000)
        _ = await vm.dispatchTap(x: 120, y: 120)
        XCTAssertNotNil(vm.lastValidatedInput)
        vm.pendingSecureText = secret
        await vm.emergencyStop()
        XCTAssertEqual(vm.pendingSecureText, "")
        XCTAssertNil(vm.lastValidatedInput)
        XCTAssertEqual(vm.selectedSession?.controlLease.holder, ControlLeaseHolder.none)
        XCTAssertEqual(vm.selectedSession?.accessMode, .off)
        XCTAssertEqual(vm.selectedSession?.privacyCurtain, .engaged(reason: .accessOff))
        XCTAssertTrue(vm.selectedSession?.telemetry.frameRedacted ?? false)
        XCTAssertTrue(vm.isCurtainOverlayVisible)

        // Browser-only history guard rejects non-browser targets (phone device)
        vm.selectSession("lv-phone-01")
        await vm.ingestTelemetry(
            LiveViewFrameTelemetryInput(
                seq: 5,
                frameWidth: 393,
                frameHeight: 852,
                viewportWidth: 393,
                viewportHeight: 852,
                capturedAtMs: clock.now(),
                ageMs: 16,
                curtainEngaged: false,
                curtainReason: nil
            )
        )
        await vm.takeControl(ttlMs: 60_000)
        let phoneNav = await vm.navigateHistory(back: true)
        XCTAssertNil(phoneNav)
        if case .invalidInputAction? = vm.lastError {} else {
            XCTFail("Expected invalidInputAction when navigating history on phoneDevice")
        }
    }
}
