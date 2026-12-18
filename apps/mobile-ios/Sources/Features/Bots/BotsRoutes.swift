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

    @MainActor
    public static func attached(to workspace: WorkspaceViewModel) -> BotsTabRoutes {
        BotsTabRoutes(
            openMachines: { workspace.isMachinePickerPresented = true },
            openAddEnvironment: { workspace.presentPairing() },
            openGoatBot: { _ in },
            openMachinesSettings: nil,
            openThread: { threadID, machineID in
                workspace.openThread(id: threadID, machineID: machineID)
            },
            refresh: { await workspace.refresh() },
            createBot: { _ in
                throw GoatCoreError.coreBindingNotAttached(operation: "createBot")
            }
        )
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
