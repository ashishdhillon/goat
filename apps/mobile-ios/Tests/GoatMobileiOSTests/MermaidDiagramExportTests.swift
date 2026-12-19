import SwiftUI
import XCTest
@testable import GoatMobileiOSCore

/// P5B1-01: a rendered Mermaid diagram opens in the media viewer (RN MermaidCodeBlock.tsx:153-198).
@MainActor
final class MermaidDiagramExportTests: XCTestCase {
    func testTheDiagramExportsToAPNGTheViewerOpens() throws {
        let url = try XCTUnwrap(MermaidDiagramExport.png(Text("A → B").font(.title), palette: .light, colorScheme: .light))
        let data = try Data(contentsOf: url)
        XCTAssertEqual(Array(data.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "a PNG file")
        let item = MermaidDiagramExport.viewerItem(url)
        XCTAssertEqual(item.title, "Mermaid diagram")
        XCTAssertEqual(item.kind, .image)
        XCTAssertEqual(item.actionTitles, ["Copy URL", "Copy image", "Save or share"])
        try? FileManager.default.removeItem(at: url)
    }
}
