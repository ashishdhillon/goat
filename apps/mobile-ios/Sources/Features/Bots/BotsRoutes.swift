import Foundation

public struct NewBotRequest: Sendable, Equatable {
    public var machineID: String
    public var name: String
    public var purpose: String
    public var shapeID: String
    /// Sent only when the server stores a member colour (RN MobileBotProfileSheet.tsx:196-197). Native has no
    /// colour-editable flag yet, so the sheet sends nil like RN does when editing is off.
    public var colorHex: String?

    public init(machineID: String, name: String, purpose: String, shapeID: String, colorHex: String? = nil) {
        self.machineID = machineID
        self.name = name
        self.purpose = purpose
        self.shapeID = shapeID
        self.colorHex = colorHex
    }
}

public struct BotCreateResult: Sendable, Equatable {
    public var botID: String
    public var machineID: String
    public var sessionThreadID: String?

    public init(botID: String, machineID: String, sessionThreadID: String?) {
        self.botID = botID
        self.machineID = machineID
        self.sessionThreadID = sessionThreadID
    }
}

/// Routes the Bots tab can reach. openMachinesSettings stays nil until the machines settings screen exists.
public struct BotsTabRoutes {
    public var openMachines: () -> Void
    public var openAddEnvironment: () -> Void
    public var openGoatBot: (String?) -> Void
    public var openMachinesSettings: (() -> Void)?
    public var openThread: (_ threadID: String, _ machineID: String) -> Void
    public var refresh: () async -> Void
    public var createBot: (NewBotRequest) async throws -> BotCreateResult
    /// Whether the GoatBot screen is registered yet; bot taps fall back to the bot's conversation until it is.
    public var canOpenGoatBot: () -> Bool = { true }

    public init(
        openMachines: @escaping () -> Void,
        openAddEnvironment: @escaping () -> Void,
        openGoatBot: @escaping (String?) -> Void,
        openMachinesSettings: (() -> Void)?,
        openThread: @escaping (_ threadID: String, _ machineID: String) -> Void,
        refresh: @escaping () async -> Void,
        createBot: @escaping (NewBotRequest) async throws -> BotCreateResult
    ) {
        self.openMachines = openMachines
        self.openAddEnvironment = openAddEnvironment
        self.openGoatBot = openGoatBot
        self.openMachinesSettings = openMachinesSettings
        self.openThread = openThread
        self.refresh = refresh
        self.createBot = createBot
    }

    /// Routes through the app navigator. A route opens only once its screen is registered
    /// (`GoatNavigator.canOpen`), so an unregistered screen never trips the navigator's assertion:
    /// - GoatBot: RN `useSelectWorkspaceDetail("GoatBot")` (BotsTabScreen.tsx:445,500-510).
    /// - SettingsEnvironmentNew / SettingsEnvironments: RN `openSettings(navigation, ...)` (BotsTabScreen.tsx:444,640,771,939).
    ///   Until Add Environment is registered, the trunk's pairing sheet stays the stand-in.
    /// - The machine pill keeps the trunk's Machines sheet flag until the fleet sheet replaces it.
    @MainActor
    public static func attached(to workspace: WorkspaceViewModel) -> BotsTabRoutes {
        let navigator = workspace.navigator
        var routes = BotsTabRoutes(
            openMachines: { workspace.isMachinePickerPresented = true },
            openAddEnvironment: {
                if navigator.canOpen(.settingsEnvironmentNew),
                   let route = GoatRoute.settingsPageRoute(.settingsEnvironmentNew) {
                    navigator.openSettings(route)
                } else {
                    workspace.presentPairing()
                }
            },
            openGoatBot: { botID in
                guard navigator.canOpen(.goatBot) else { return }
                navigator.selectDetail(.goatBot(botId: botID))
            },
            openMachinesSettings: {
                if navigator.canOpen(.settingsEnvironments),
                   let route = GoatRoute.settingsPageRoute(.settingsEnvironments) {
                    navigator.openSettings(route)
                } else {
                    // Until Machines settings is registered, the trunk's machine list is the stand-in.
                    workspace.isMachinePickerPresented = true
                }
            },
            openThread: { threadID, machineID in
                workspace.openThread(id: threadID, machineID: machineID)
            },
            refresh: { await workspace.refresh() },
            createBot: { _ in
                throw GoatCoreError.coreBindingNotAttached(operation: "createBot")
            }
        )
        routes.canOpenGoatBot = { navigator.canOpen(.goatBot) }
        return routes
    }
}

/// WorkspaceMuseDock.tsx opens GoatBot with no member id.
public enum BotsDockRoute {
    public static let goatBotID: String? = nil
}

@MainActor
public final class TaskBotsRecoveryScheduler: BotsRecoveryScheduling {
    private var task: Task<Void, Never>?

    public init() {}

    public func schedule(afterSeconds seconds: Int, execute: @escaping @MainActor () -> Void) {
        task?.cancel()
        task = Task { @MainActor in
            if seconds > 0 {
                try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
            }
            guard !Task.isCancelled else { return }
            execute()
        }
    }

    public func cancel() {
        task?.cancel()
        task = nil
    }
}
