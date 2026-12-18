import Foundation

/// Per-computer bot pins (apps/mobile/src/features/goat-bot/mobileBotPinned.ts:7-63).
public protocol BotPinStore: AnyObject {
    func pinnedIDs(for computer: String) -> [String]?
    func setPinnedIDs(_ ids: [String], for computer: String)
}

public final class UserDefaultsBotPinStore: BotPinStore {
    public static let storageKey = "goat.bots-pinned.v1"
    public static let maxComputers = 64

    public init(defaults: UserDefaults = .standard) {
        _ = defaults
    }

    public func pinnedIDs(for computer: String) -> [String]? {
        _ = computer
        return ["__stub__"]
    }

    public func setPinnedIDs(_ ids: [String], for computer: String) {
        _ = (ids, computer)
    }
}
