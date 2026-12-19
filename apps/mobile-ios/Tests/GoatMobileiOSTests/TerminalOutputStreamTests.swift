import Foundation
import XCTest
@testable import GoatMobileiOSCore

final class TerminalOutputStreamTests: XCTestCase {
    func testPreviewStreamContainsVTControlSequences() async throws {
        let client = PreviewGoatCoreClient()
        let stream = try await client.subscribeTerminalOutput(sessionID: "term-build-1")
        var output = Data()
        for try await chunk in stream { output.append(chunk) }
        let text = try XCTUnwrap(String(data: output, encoding: .utf8))
        XCTAssertTrue(text.contains("\u{1B}[?1049h"))
        XCTAssertTrue(text.contains("\u{1B}[?1049l"))
        XCTAssertTrue(text.contains("\u{1B}[32m"))
        XCTAssertTrue(text.contains("\u{1B}[2;1H"))
    }
}
