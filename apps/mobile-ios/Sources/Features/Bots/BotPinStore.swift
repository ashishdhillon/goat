import Foundation

/// Per-computer bot pins (apps/mobile/src/features/goat-bot/mobileBotPinned.ts:7-63).
/// Nil is no choice yet. An empty list is an explicit choice and stays empty.
public protocol BotPinStore: AnyObject {
    func pinnedIDs(for computer: String) -> [String]?
    func setPinnedIDs(_ ids: [String], for computer: String)
}

public final class UserDefaultsBotPinStore: BotPinStore {
    public static let storageKey = "goat.bots-pinned.v1"
    public static let maxComputers = 64

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func pinnedIDs(for computer: String) -> [String]? {
        read().first { $0.computer == computer }?.ids
    }

    public func setPinnedIDs(_ ids: [String], for computer: String) {
        var entries = read().filter { $0.computer != computer }
        entries.append(PinEntry(computer: computer, ids: ids))
        if entries.count > Self.maxComputers {
            entries.removeFirst(entries.count - Self.maxComputers)
        }
        write(entries)
    }

    private struct PinEntry {
        var computer: String
        var ids: [String]
    }

    private func read() -> [PinEntry] {
        guard let raw = storedString(),
              let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }
        let order = BotPinJSON.objectKeyOrder(raw)
        let keys = order.isEmpty ? Array(object.keys) : order
        return keys.compactMap { key in
            guard let values = object[key] as? [Any] else { return nil }
            return PinEntry(computer: key, ids: values.compactMap { $0 as? String })
        }
    }

    private func storedString() -> String? {
        if let text = defaults.string(forKey: Self.storageKey) { return text }
        if let data = defaults.data(forKey: Self.storageKey) {
            return String(data: data, encoding: .utf8)
        }
        return nil
    }

    private func write(_ entries: [PinEntry]) {
        let body = entries.map { entry in
            let ids = entry.ids.map(BotPinJSON.quote).joined(separator: ",")
            return "\(BotPinJSON.quote(entry.computer)):[\(ids)]"
        }.joined(separator: ",")
        defaults.set("{\(body)}", forKey: Self.storageKey)
    }
}

enum BotPinJSON {
    private static let slash = String(UnicodeScalar(92)!)
    private static let quote = String(UnicodeScalar(34)!)

    static func quote(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: slash, with: slash + slash)
            .replacingOccurrences(of: quote, with: slash + quote)
        return quote + escaped + quote
    }

    /// Top-level object keys in source order. Unreadable input returns an empty list.
    static func objectKeyOrder(_ raw: String) -> [String] {
        let q = Character(UnicodeScalar(34)!)
        var index = raw.startIndex
        func skipSpace() {
            while index < raw.endIndex, raw[index].isWhitespace {
                index = raw.index(after: index)
            }
        }
        func readString() -> String? {
            guard index < raw.endIndex, raw[index] == q else { return nil }
            index = raw.index(after: index)
            var out = ""
            while index < raw.endIndex {
                let character = raw[index]
                index = raw.index(after: index)
                if character == Character(slash) {
                    guard index < raw.endIndex else { return nil }
                    out.append(raw[index])
                    index = raw.index(after: index)
                } else if character == q {
                    return out
                } else {
                    out.append(character)
                }
            }
            return nil
        }
        func skipValue() -> Bool {
            skipSpace()
            guard index < raw.endIndex else { return false }
            if raw[index] == q {
                return readString() != nil
            }
            if raw[index] == "[" || raw[index] == "{" {
                let open = raw[index]
                let close: Character = open == "[" ? "]" : "}"
                var depth = 0
                while index < raw.endIndex {
                    let character = raw[index]
                    if character == q {
                        guard readString() != nil else { return false }
                        continue
                    }
                    index = raw.index(after: index)
                    if character == open { depth += 1 }
                    if character == close {
                        depth -= 1
                        if depth == 0 { return true }
                    }
                }
                return false
            }
            while index < raw.endIndex, !",}]".contains(raw[index]) {
                index = raw.index(after: index)
            }
            return true
        }
        skipSpace()
        guard index < raw.endIndex, raw[index] == "{" else { return [] }
        index = raw.index(after: index)
        var keys: [String] = []
        while index < raw.endIndex {
            skipSpace()
            if index < raw.endIndex, raw[index] == "}" { break }
            guard let key = readString() else { return [] }
            skipSpace()
            guard index < raw.endIndex, raw[index] == ":" else { return [] }
            index = raw.index(after: index)
            guard skipValue() else { return [] }
            keys.append(key)
            skipSpace()
            if index < raw.endIndex, raw[index] == "," {
                index = raw.index(after: index)
                continue
            }
            break
        }
        return keys
    }
}
