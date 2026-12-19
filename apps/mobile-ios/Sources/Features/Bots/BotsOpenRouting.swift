import Foundation

/// Where a bot tap goes. RN pushes GoatBot, the bot's own conversation (BotsTabScreen.tsx:495-510, its
/// session ref at :106-115). Until the GoatBot screen is registered the bot's conversation thread opens
/// directly, the same conversation that screen shows; a bot with no conversation yet stays put.
public enum BotTapTarget: Sendable, Equatable {
    case goatBot(botID: String?)
    case conversation(threadID: String)
    case none

    public static func resolve(goatBotAvailable: Bool, isMain: Bool, botID: String, conversationThreadID: String?) -> BotTapTarget {
        if goatBotAvailable { return .goatBot(botID: isMain ? nil : botID) }
        if let conversationThreadID { return .conversation(threadID: conversationThreadID) }
        return .none
    }
}

/// What the person is looking at, compared before a late create answer opens anything (RN
/// `whereNow(navigation) === tapped`, BotsTabScreen.tsx:653-667). Retained tabs stay mounted, so being mounted
/// is not enough.
public struct BotsScreenLocation: Equatable {
    public let slot: WorkspaceSlot
    public let path: [GoatRoute]
    public let presentationIDs: [UUID]

    @MainActor
    public init(_ navigator: GoatNavigator) {
        slot = navigator.activeSlot
        path = navigator.path
        presentationIDs = navigator.presentations.map(\.id)
    }
}
