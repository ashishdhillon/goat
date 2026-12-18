import Foundation

public enum BotQuickLaunchState: Sendable, Equatable {
    case idle
    case launching
    case launched(ThreadSummary)
    case failed(String)
}

public struct BotsFilterState: Sendable, Equatable {
    public var searchQuery: String
    public var ownedAgentsOnly: Bool

    public init(searchQuery: String = "", ownedAgentsOnly: Bool = false) {
        self.searchQuery = searchQuery
        self.ownedAgentsOnly = ownedAgentsOnly
    }
}

public enum BotsPrimaryHeaderAction: Sendable, Equatable {
    case quickLaunch(BotRosterItem)
    case pairMachine
}

/// Pure presentation contract for bot row activity badges (`PHIL-02` Default Is Silent, `PHIL-03` Tactile Monochrome).
public struct BotActivityPresentation: Sendable, Equatable {
    public enum Tone: Sendable, Equatable {
        case neutral
        case attention
        case danger
    }

    public let label: String
    public let tone: Tone

    public init(label: String, tone: Tone) {
        self.label = label
        self.tone = tone
    }

    /// Returns `nil` for `.idle` so default/resting bots stay silent without redundant status badges.
    public static func presentation(for state: BotActivityState) -> BotActivityPresentation? {
        switch state {
        case .working:
            return BotActivityPresentation(label: "Working", tone: .neutral)
        case .needsAttention:
            return BotActivityPresentation(label: "Needs you", tone: .attention)
        case .idle:
            return nil
        case .offline:
            return BotActivityPresentation(label: "Offline", tone: .danger)
        }
    }

    /// Suppresses redundant default `"OK"` / `"Success"` routine outcome pills (`PHIL-02`).
    public static func shouldDisplayScheduleOutcome(_ outcomeLabel: String) -> Bool {
        let normalized = outcomeLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        return normalized != "ok" && normalized != "success"
    }
}

/// Roster split shared with RN rosterSections (apps/mobile/modules/goat-bot-roster/src/layout.ts:31-58).
public enum BotRosterKind: String, Sendable, Equatable {
    case main
    case member
}

public struct BotRosterEntry: Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: BotRosterKind

    public init(id: String, kind: BotRosterKind) {
        self.id = id
        self.kind = kind
    }

    /// Native BotRosterItem has no role field. bot-main is main, otherwise the first entry is.
    /// RN BotsTabScreen.tsx:509-511.
    public static func entries(from bots: [BotRosterItem]) -> [BotRosterEntry] {
        guard let mainID = bots.first(where: { $0.id == "bot-main" })?.id ?? bots.first?.id else {
            return []
        }
        return bots.map { BotRosterEntry(id: $0.id, kind: $0.id == mainID ? .main : .member) }
    }
}

public struct BotRosterSections: Sendable, Equatable {
    public static let maxPinnedBots = 6
    public static let defaultPinnedBots = 3
    public static let collapsedUnpinnedBots = 6

    public let defaultPinnedIds: [String]
    public let pinned: [BotRosterEntry]
    public let unpinned: [BotRosterEntry]
    public let visibleUnpinned: [BotRosterEntry]
    public let hiddenCount: Int
    public let canPinMore: Bool
    public let collapsible: Bool

    public init(
        defaultPinnedIds: [String],
        pinned: [BotRosterEntry],
        unpinned: [BotRosterEntry],
        visibleUnpinned: [BotRosterEntry],
        hiddenCount: Int,
        canPinMore: Bool,
        collapsible: Bool
    ) {
        self.defaultPinnedIds = defaultPinnedIds
        self.pinned = pinned
        self.unpinned = unpinned
        self.visibleUnpinned = visibleUnpinned
        self.hiddenCount = hiddenCount
        self.canPinMore = canPinMore
        self.collapsible = collapsible
    }

    public static func resolve(
        entries: [BotRosterEntry],
        customPinnedIds: [String]?,
        showAll: Bool
    ) -> BotRosterSections {
        _ = (entries, customPinnedIds, showAll)
        return BotRosterSections(
            defaultPinnedIds: [],
            pinned: [],
            unpinned: [],
            visibleUnpinned: [],
            hiddenCount: -1,
            canPinMore: false,
            collapsible: false
        )
    }
}

/// Status line (BotsTabScreen.rosterStatus.ts:109-124) with the audit native mapping.
public struct BotStatusLine: Sendable, Equatable {
    public let needsYou: Bool
    public let working: Bool
    public let subtitle: String

    public init(needsYou: Bool, working: Bool, subtitle: String) {
        self.needsYou = needsYou
        self.working = working
        self.subtitle = subtitle
    }

    public static func resolve(_ bot: BotRosterItem, isMain: Bool) -> BotStatusLine {
        _ = (bot, isMain)
        return BotStatusLine(needsYou: false, working: false, subtitle: "stub")
    }
}

public struct BotsBodyInput: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    public var phase: Phase
    public var hasSnapshot: Bool
    public var machineCount: Int
    public var onlineCount: Int
    public var activeMachineName: String?
    public var activeMachineOnline: Bool
    public var retryPossible: Bool

    public init(
        phase: Phase,
        hasSnapshot: Bool = false,
        machineCount: Int = 0,
        onlineCount: Int = 0,
        activeMachineName: String? = nil,
        activeMachineOnline: Bool = false,
        retryPossible: Bool = false
    ) {
        self.phase = phase
        self.hasSnapshot = hasSnapshot
        self.machineCount = machineCount
        self.onlineCount = onlineCount
        self.activeMachineName = activeMachineName
        self.activeMachineOnline = activeMachineOnline
        self.retryPossible = retryPossible
    }
}

public struct BotsRecoveryControl: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case retry
        case manageMachines
    }

    public let label: String
    public let kind: Kind
    public let delaySeconds: Int

    public init(label: String, kind: Kind, delaySeconds: Int) {
        self.label = label
        self.kind = kind
        self.delaySeconds = delaySeconds
    }
}

public struct BotsPendingBody: Sendable, Equatable {
    public let facePlaceholders: Int
    public let rowPlaceholders: Int
    public let showsMorePlaceholder: Bool
    public let syncingLine: String
    public let recovery: BotsRecoveryControl?

    public init(
        facePlaceholders: Int,
        rowPlaceholders: Int,
        showsMorePlaceholder: Bool,
        syncingLine: String,
        recovery: BotsRecoveryControl?
    ) {
        self.facePlaceholders = facePlaceholders
        self.rowPlaceholders = rowPlaceholders
        self.showsMorePlaceholder = showsMorePlaceholder
        self.syncingLine = syncingLine
        self.recovery = recovery
    }
}

public struct BotsConnectionStrip: Sendable, Equatable {
    public let title: String
    public let message: String
    public let symbolName: String
    public let recovery: BotsRecoveryControl

    public init(title: String, message: String, symbolName: String, recovery: BotsRecoveryControl) {
        self.title = title
        self.message = message
        self.symbolName = symbolName
        self.recovery = recovery
    }
}

/// Body selection (BotsTabScreen.tsx:415-447 and 784-952).
public enum BotsBodyState: Sendable, Equatable {
    case pending(BotsPendingBody)
    case pairCard
    case roster(strip: BotsConnectionStrip?)

    public static func resolve(_ input: BotsBodyInput) -> BotsBodyState {
        _ = input
        return .roster(strip: nil)
    }
}

public struct BotsNewBotContext: Sendable, Equatable {
    public var loadingCatalog: Bool
    public var hasMachine: Bool
    public var syncing: Bool
    public var activeMachineID: String?
    public var activeMachineName: String?
    public var activeMachineOnline: Bool

    public init(
        loadingCatalog: Bool = false,
        hasMachine: Bool = false,
        syncing: Bool = false,
        activeMachineID: String? = nil,
        activeMachineName: String? = nil,
        activeMachineOnline: Bool = false
    ) {
        self.loadingCatalog = loadingCatalog
        self.hasMachine = hasMachine
        self.syncing = syncing
        self.activeMachineID = activeMachineID
        self.activeMachineName = activeMachineName
        self.activeMachineOnline = activeMachineOnline
    }
}

public enum BotsNewBotOutcome: Sendable, Equatable {
    case ignore
    case openAddEnvironment
    case alert(title: String, message: String)
    case present(machineID: String)
}

/// Plus gate (BotsTabScreen.tsx:624-649).
public enum BotsNewBotGate {
    public static func evaluate(_ context: BotsNewBotContext) -> BotsNewBotOutcome {
        _ = context
        return .present(machineID: "stub")
    }
}

public enum NewBotNaming {
    /// packages/goat2-client/src/shared/goatBotNames.ts:6-12.
    public static func generatedName(taken: [String]) -> String {
        _ = taken
        return "stub"
    }
}

public enum CreatedBotOpen: Sendable, Equatable {
    case goatBot(String)
    case thread(threadID: String, machineID: String)
    case none
}

/// Post-create open (BotsTabScreen.tsx:653-670). App-active, readable and route-unchanged have no native signal.
public enum NewBotCreateRouting {
    public static func open(
        tabMounted: Bool,
        activeMachineID: String?,
        openedOnMachineID: String,
        resultMachineID: String,
        botID: String,
        sessionThreadID: String?
    ) -> CreatedBotOpen {
        _ = (tabMounted, activeMachineID, openedOnMachineID, resultMachineID, botID, sessionThreadID)
        return .none
    }
}

@MainActor
public protocol BotsRecoveryScheduling: AnyObject {
    func schedule(afterSeconds seconds: Int, execute: @escaping @MainActor () -> Void)
    func cancel()
}

@MainActor
public final class ManualBotsRecoveryScheduler: BotsRecoveryScheduling {
    public private(set) var delays: [Int] = []
    private var pending: [() -> Void] = []

    public init() {}

    public func schedule(afterSeconds seconds: Int, execute: @escaping @MainActor () -> Void) {
        delays.append(seconds)
        if seconds == 0 {
            execute()
        } else {
            pending.append(execute)
        }
    }

    public func fire() {
        let work = pending
        pending.removeAll()
        work.forEach { $0() }
    }

    public func cancel() {
        pending.removeAll()
    }
}
