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
        for path in ["main.swift", "movie.mp4", "index.html", "file.pdf", "table.csv", "archive.zip"] {
            let file = FilePresentation(path: path, line: nil)
            XCTAssertEqual(file.mode, .source, path)
            XCTAssertFalse(file.hasModeSwitch, path)
        }
    }
}
