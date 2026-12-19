import XCTest
@testable import GoatMobileiOSCore

final class FilesPresentationTests: XCTestCase {
    func testDefaultModesAndSwitch() {
        let markdown = FilePresentation(path: "README.MD", line: nil)
        XCTAssertEqual(markdown.mode, .preview)
        XCTAssertTrue(markdown.hasModeSwitch)
        XCTAssertEqual(FilePresentation(path: "README.md", line: 3).mode, .source)
        XCTAssertEqual(FilePresentation(path: "README.md", line: 0).mode, .preview)
        let image = FilePresentation(path: "assets/photo.png", line: nil)
        XCTAssertEqual(image.mode, .preview)
        XCTAssertFalse(image.hasModeSwitch)
        for path in ["main.swift", "movie.mp4", "index.html", "file.pdf", "table.csv", "archive.zip", "image.SVG"] {
            let file = FilePresentation(path: path, line: nil)
            XCTAssertEqual(file.mode, .source, path)
            XCTAssertFalse(file.hasModeSwitch, path)
        }
    }

    @MainActor
    func testImagePresentationRequiresLoadedImageAndCanClose() {
        let model = FileScreenViewModel(threadID: nil, client: PreviewGoatCoreClient(), path: "a.png", line: nil)
        model.openImage()
        XCTAssertFalse(model.imagePresented)
        model.state = .image(Data([1]))
        model.openImage()
        XCTAssertTrue(model.imagePresented)
        model.closeImage()
        XCTAssertFalse(model.imagePresented)
    }

    @MainActor
    func testFolderCreationBusyBlocksSecondRequestAndErrorDoesNotDismiss() async {
        let model = FilesBrowserViewModel(client: PreviewGoatCoreClient())
        var continuation: CheckedContinuation<Void, any Error>?
        let first = Task { @MainActor in
            await model.createFolder("new") { _ in
                try await withCheckedThrowingContinuation { continuation = $0 }
            }
        }
        while continuation == nil { await Task.yield() }
        XCTAssertTrue(model.isCreatingFolder)
        var secondCalled = false
        let second = await model.createFolder("other") { _ in secondCalled = true }
        XCTAssertFalse(second)
        XCTAssertFalse(secondCalled)
        continuation?.resume(throwing: GoatCoreError.rpcFailure(message: "failed"))
        let created = await first.value
        XCTAssertFalse(created) // The sheet only dismisses after a true result.
        XCTAssertFalse(model.isCreatingFolder)
        XCTAssertEqual(model.folderError, "The folder could not be created.")
    }
    @MainActor
    func testCreateNestedFolderSelectsAndExpandsParents() async {
        let client = PreviewGoatCoreClient()
        let model = FilesBrowserViewModel(threadID: "thread", client: client)
        await model.load()
        await model.loadWriteCapability()
        XCTAssertTrue(model.canWriteFiles)
        let invalid = await model.createFolder("../outside")
        XCTAssertFalse(invalid)
        XCTAssertNotNil(model.folderError)
        let created = await model.createFolder("apps/new-folder/child")
        XCTAssertTrue(created)
        XCTAssertEqual(model.selectedDirectoryPath, "apps/new-folder/child")
        XCTAssertTrue(model.scopedEntries.contains { $0.path == "apps/new-folder/child" })
        let duplicate = await model.createFolder("apps/new-folder/child")
        XCTAssertFalse(duplicate)
        XCTAssertNotNil(model.folderError)
    }

    @MainActor
    func testSearchStartsCollapsedAndClosingClearsQueryAndResults() async {
        let model = FilesBrowserViewModel(client: PreviewGoatCoreClient())
        XCTAssertFalse(model.searchOpen)
        model.toggleSearch()
        XCTAssertTrue(model.searchOpen)
        await model.updateSearchQuery("GoatTokens")
        XCTAssertFalse(model.searchResults.isEmpty)
        model.toggleSearch()
        XCTAssertFalse(model.searchOpen)
        XCTAssertEqual(model.searchQuery, "")
        XCTAssertTrue(model.searchResults.isEmpty)
    }

    @MainActor
    func testPreviewImageAndTreeErrorRecovery() async {
        let client = PreviewGoatCoreClient()
        let image = FileScreenViewModel(threadID: "thread", client: client, path: "assets/goat-icon.png", line: nil)
        await image.load()
        if case .image(let data) = image.state {
            XCTAssertGreaterThan(data.count, 100)
        } else {
            XCTFail("Expected preview image data")
        }
        let tree = FilesBrowserViewModel(client: client)
        client.forcedError = .rpcFailure(message: "offline")
        await tree.load()
        if case .failed(let message) = tree.treeState { XCTAssertTrue(message.contains("offline")) }
        else { XCTFail("Expected a tree error") }
        client.forcedError = nil
        await tree.load()
        XCTAssertFalse(tree.scopedEntries.isEmpty)
    }

    func testNestedFolderPathNormalization() {
        XCTAssertEqual(NewFolderPath.normalize(" src/./child//leaf "), "src/child/leaf")
        XCTAssertEqual(NewFolderPath.normalize("src\\child"), "src/child")
        for invalid in ["", ".", "../outside", "/outside", "~/outside", "C:\\outside", "bad\0name"] {
            XCTAssertNil(NewFolderPath.normalize(invalid), invalid)
        }
    }

    @MainActor
    func testActionsFollowModeAndContentState() {
        let model = FileScreenViewModel(threadID: nil, client: PreviewGoatCoreClient(), path: "README.md", line: nil)
        XCTAssertEqual(model.actions, [.preview, .source, .copyPath])
        model.mode = .source
        model.state = .content(GoatFileContent(contents: "hello", truncated: false))
        XCTAssertEqual(model.actions, [.preview, .source, .wordWrap, .selectText, .copyPath, .copyContents])
        model.state = .content(GoatFileContent(contents: "hello", truncated: true))
        XCTAssertEqual(model.actions.last, .copyPreview)
        let image = FileScreenViewModel(threadID: nil, client: PreviewGoatCoreClient(), path: "a.png", line: nil)
        XCTAssertEqual(image.actions, [.copyPath, .refresh])
    }

}
