import Foundation

/// Includes the mounted route before its session list arrives (terminalMenu.ts:67-80,
/// packages/goat2-client/src/shared/terminalLabels.ts:3-6,29-40).
public func nextOpenTerminalId(listed: [String], active: String?) -> String {
    var ids = listed.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    if let active, !active.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !ids.contains(active) {
        ids.append(active)
    }
    let expression = try! NSRegularExpression(pattern: "^term(?:inal)?-([0-9]+)(?:-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})?$", options: .caseInsensitive)
    let used = Set(ids.compactMap { id -> String? in
        let range = NSRange(id.startIndex..., in: id)
        guard let match = expression.firstMatch(in: id, range: range),
              let number = Range(match.range(at: 1), in: id) else { return nil }
        return String(id[number])
    })
    var index = 1
    while used.contains(String(index)) { index += 1 }
    return "term-\(index)"
}

/// Compose sends a sanitized bracketed paste (terminalInput.ts:81-96).
public func terminalBracketedPaste(_ text: String, sendEnter: Bool) -> String {
    guard !text.isEmpty else { return "" }
    let stripped = text.replacingOccurrences(of: "\u{1b}[200~", with: "")
        .replacingOccurrences(of: "\u{1b}[201~", with: "")
    let normalized = stripped.replacingOccurrences(of: "\r\n", with: "\r")
        .replacingOccurrences(of: "\n", with: "\r")
    let clean = String(String.UnicodeScalarView(normalized.unicodeScalars.map { scalar in
        let code = scalar.value
        return (code <= 8 || code == 11 || code == 12 || (14...31).contains(code) || code == 127)
            ? UnicodeScalar(32)! : scalar
    }))
    return "\u{1b}[200~\(clean)\u{1b}[201~" + (sendEnter ? "\r" : "")
}

/// Terminal size defaults and bounds (terminalPreferences.ts:1-11, TerminalHeader.tsx:71-88).
public final class TerminalTextSize {
    private let defaults: UserDefaults
    private let key = "terminalFontSize"
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public var value: Double {
        guard let number = defaults.object(forKey: key) as? NSNumber, number.doubleValue.isFinite else { return 10.5 }
        return min(14, max(6, number.doubleValue))
    }
    public func adjust(by step: Double) {
        defaults.set(min(14, max(6, value + step)), forKey: key)
    }
}

/// Confirmation names all affected terminals (terminalClose.ts:9-23).
public func terminalCloseCopy(labels: [String]) -> (title: String, message: String) {
    if labels.count == 1 {
        return ("Close terminal \"\(labels[0])\"?", "This stops the running process and clears its history.")
    }
    let names = labels.map { "\"\($0)\"" }.joined(separator: ", ")
    return ("Close \(labels.count) terminals?", "This stops their running processes and clears their histories: \(names).")
}

/// RN key order, including host-specific modifiers (TerminalOverlayControls.tsx:36-69).
public func terminalToolbarKeys(isMac: Bool) -> [String] {
    ["↑", "↓", "←", "→", "esc"] + (isMac ? ["cmd", "ctrl"] : ["ctrl", "alt"]) +
    ["tab", "paste", "clear", "~", "|", "/", "-", "home", "end", "pgup", "pgdn", "compose", "browse"]
}

/// Applies the selected modifier once to the next PTY write (terminalInput.ts:26-74).
public struct TerminalPendingModifier {
    public enum Modifier { case ctrl, meta }
    public private(set) var pending: Modifier?
    public init() {}
    public mutating func toggle(_ modifier: Modifier) { pending = pending == modifier ? nil : modifier }
    public mutating func consume(_ input: String) -> String {
        guard let modifier = pending else { return input }
        pending = nil
        let parameter = modifier == .ctrl ? "5" : "3"
        if input.count == 3, (input.hasPrefix("\u{1b}[") || input.hasPrefix("\u{1b}O")),
           let last = input.last, "ABCDHF".contains(last) {
            return "\u{1b}[1;\(parameter)\(last)"
        }
        if input == "\u{1b}[5~" || input == "\u{1b}[6~" {
            return "\u{1b}[\(input.dropFirst(2).first!);\(parameter)~"
        }
        if modifier == .meta { return "\u{1b}" + input }
        guard let first = input.unicodeScalars.first else { return input }
        let value = first.value
        if (65...90).contains(value) || (97...122).contains(value) {
            return String(UnicodeScalar((value | 32) - 96)!)
        }
        let controls: [UInt32: UInt32] = [64: 0, 91: 27, 92: 28, 93: 29, 94: 30, 95: 31, 63: 127]
        if let control = controls[value] { return String(UnicodeScalar(control)!) }
        return input
    }
}
