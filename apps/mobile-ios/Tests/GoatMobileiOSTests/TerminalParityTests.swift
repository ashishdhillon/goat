import XCTest
@testable import GoatMobileiOSCore

final class TerminalParityTests: XCTestCase {
    func testNextOpenTerminalCountsMountedIDBeforeListLoads() {
        XCTAssertEqual(nextOpenTerminalId(listed: [], active: "term-1"), "term-2")
        XCTAssertEqual(nextOpenTerminalId(listed: ["term-1", "terminal-3"], active: "term-2"), "term-4")
        XCTAssertEqual(nextOpenTerminalId(listed: ["term-1", "term-3"], active: "term-1"), "term-2")
        XCTAssertEqual(nextOpenTerminalId(listed: ["  "], active: nil), "term-1")
    }

    func testBracketedComposeSanitizesMarkersAndPreservesUnicode() {
        XCTAssertEqual(terminalBracketedPaste("한글\nhi\u{1b}[201~\u{7}", sendEnter: true),
                       "\u{1b}[200~한글\rhi \u{1b}[201~\r")
        XCTAssertEqual(terminalBracketedPaste("", sendEnter: true), "")
        XCTAssertEqual(terminalBracketedPaste("a\r\nb\tc", sendEnter: false),
                       "\u{1b}[200~a\rb\tc\u{1b}[201~")
    }

    func testFontSizeBoundsAndPersistence() {
        let name = "TerminalParityTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let sizes = TerminalTextSize(defaults: defaults)
        XCTAssertEqual(sizes.value, 10.5)
        sizes.adjust(by: 0.5)
        XCTAssertEqual(TerminalTextSize(defaults: defaults).value, 11)
        sizes.adjust(by: 100)
        XCTAssertEqual(sizes.value, 14)
        sizes.adjust(by: -100)
        XCTAssertEqual(sizes.value, 6)
    }

    func testCloseCopyNamesEveryTerminal() {
        XCTAssertEqual(terminalCloseCopy(labels: ["Shell"]).title, "Close terminal \"Shell\"?")
        let copy = terminalCloseCopy(labels: ["One", "Two"])
        XCTAssertEqual(copy.title, "Close 2 terminals?")
        XCTAssertEqual(copy.message, "This stops their running processes and clears their histories: \"One\", \"Two\".")
    }
    func testKeyOrderAndModifierLatch() {
        XCTAssertEqual(terminalToolbarKeys(isMac: false), ["↑", "↓", "←", "→", "esc", "ctrl", "alt", "tab", "paste", "clear", "~", "|", "/", "-", "home", "end", "pgup", "pgdn", "compose", "browse"])
        XCTAssertEqual(Array(terminalToolbarKeys(isMac: true)[5...6]), ["cmd", "ctrl"])
        var modifier = TerminalPendingModifier()
        modifier.toggle(.ctrl)
        XCTAssertEqual(modifier.consume("c"), "\u{3}")
        XCTAssertEqual(modifier.consume("c"), "c")
        modifier.toggle(.meta)
        modifier.toggle(.meta)
        XCTAssertEqual(modifier.consume("x"), "x")
        modifier.toggle(.meta)
        XCTAssertEqual(modifier.consume("hello"), "\u{1b}hello")
        modifier.toggle(.ctrl)
        XCTAssertEqual(modifier.consume("\u{1b}[A"), "\u{1b}[1;5A")
    }

}
