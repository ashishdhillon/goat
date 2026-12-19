import CoreGraphics
import Foundation
import XCTest
@testable import GoatMobileiOSCore

final class MediaStudioPass7ParityTests: XCTestCase {
    @MainActor
    func testP7T2a12MultiSelectPhotoUploadAndInlineWrapLayout() async throws {
        // 1. Multi-select reference uploads match RN `pickComposerImages` + `pickPhotos` (`MobileMediaPromptCapsule.tsx:76-87`).
        let client = PreviewMediaStudioClient()
        let vm = MediaStudioViewModel(environmentId: "env-mac-studio", client: client)
        let png = try XCTUnwrap(MediaStudioPreviewFixtures.makeStudioArtworkPNG(seed: 1, aspectRatio: "1:1"))

        XCTAssertEqual(MediaStudioViewModel.maxPhotoPickerReferences, 100)
        XCTAssertEqual(vm.remainingPhotoPickerSlots, 100)

        let allOk = await vm.uploadReferences([
            MediaStudioPickedImage(data: png, mimeType: "image/png"),
            MediaStudioPickedImage(data: png, mimeType: "image/jpeg"),
        ])
        XCTAssertTrue(allOk)
        XCTAssertEqual(vm.draft.references.count, 2)
        XCTAssertEqual(vm.remainingPhotoPickerSlots, 98)
        XCTAssertNil(vm.capsuleHint)

        // Partial failure sets `"Could not add image"` while still uploading subsequent valid items.
        let partialOk = await vm.uploadReferences([
            MediaStudioPickedImage(data: png, mimeType: "image/svg+xml"),
            MediaStudioPickedImage(data: png, mimeType: "image/webp"),
        ])
        XCTAssertFalse(partialOk)
        XCTAssertEqual(vm.draft.references.count, 3)
        XCTAssertEqual(vm.capsuleHint, "Could not add image")

        // When already at the 100-attachment ceiling, upload refuses cleanly with `"Could not add image"`.
        vm.capsuleHint = nil
        vm.draft.references = (0..<MediaStudioViewModel.maxPhotoPickerReferences).map { idx in
            MediaStudioReference(path: ".goat/media/inputs/ref-\(idx).png")
        }
        XCTAssertEqual(vm.remainingPhotoPickerSlots, 0)
        let blocked = await vm.uploadReferences([MediaStudioPickedImage(data: png, mimeType: "image/png")])
        XCTAssertFalse(blocked)
        XCTAssertEqual(vm.draft.references.count, 100)
        XCTAssertEqual(vm.capsuleHint, "Could not add image")

        // 2. Inline wrap geometry matches RN `flex-row flex-wrap items-center gap-1` + `min-w-[120px] flex-1`
        // (`MobileMediaPromptCapsule.tsx:160-200`).
        // Case A: 1 reference chip (68x40) + `+` button (40x40) + prompt (min 120, natural height 36) in 350pt container.
        // Remaining width = 350 - 68 - 4 - 40 - 4 = 234 >= 120 -> all 3 sit on row 0, prompt stretches to 234pt.
        let inlineFit = MediaStudioPromptInlineWrap.layout(
            fixedItemSizes: [CGSize(width: 68, height: 40), CGSize(width: 40, height: 40)],
            trailingSizeForWidth: { width in CGSize(width: width, height: 36) },
            containerWidth: 350,
            spacing: 4,
            trailingMinWidth: 120
        )
        XCTAssertEqual(inlineFit.frames.count, 3)
        XCTAssertEqual(inlineFit.frames[0].minY, 0, accuracy: 0.5)
        XCTAssertEqual(inlineFit.frames[1].minY, 0, accuracy: 0.5)
        XCTAssertEqual(inlineFit.frames[2].minX, 116, accuracy: 0.5)
        XCTAssertEqual(inlineFit.frames[2].width, 234, accuracy: 0.5)
        XCTAssertEqual(inlineFit.totalSize.height, 40, accuracy: 0.5)

        // Case B: 3 reference chips (68x40 each) + `+` (40x40) -> used width = 68*3 + 40 + 4*3 = 256;
        // remaining = 350 - 256 - 4 = 90 < 120 -> prompt wraps to row 1 at full width 350.
        let wrappedPrompt = MediaStudioPromptInlineWrap.layout(
            fixedItemSizes: [
                CGSize(width: 68, height: 40),
                CGSize(width: 68, height: 40),
                CGSize(width: 68, height: 40),
                CGSize(width: 40, height: 40),
            ],
            trailingSizeForWidth: { width in CGSize(width: width, height: 36) },
            containerWidth: 350,
            spacing: 4,
            trailingMinWidth: 120
        )
        XCTAssertEqual(wrappedPrompt.frames.count, 5)
        XCTAssertEqual(wrappedPrompt.frames[3].minY, 0, accuracy: 0.5)
        XCTAssertEqual(wrappedPrompt.frames[4].minX, 0, accuracy: 0.5)
        XCTAssertEqual(wrappedPrompt.frames[4].minY, 44, accuracy: 0.5)
        XCTAssertEqual(wrappedPrompt.frames[4].width, 350, accuracy: 0.5)
        XCTAssertEqual(wrappedPrompt.totalSize.height, 80, accuracy: 0.5)

        // 3. Multi-select PhotosPicker guard (prevents regression to single-select `PhotosPickerItem?`).
        let capsuleURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/Features/MediaStudio/MediaStudioPromptCapsule.swift")
        let capsuleSource = try String(contentsOf: capsuleURL, encoding: .utf8)
        XCTAssertTrue(capsuleSource.contains("[PhotosPickerItem]"))
        XCTAssertTrue(capsuleSource.contains("maxSelectionCount:"))
        XCTAssertFalse(capsuleSource.contains("PhotosPickerItem?"))
    }
}
