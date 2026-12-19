import SwiftUI

/// The shipping GOAT Bot service: GoatCoreClientProtocol has no bot chat calls yet, so every operation fails closed
/// with `GoatCoreError.coreBindingNotAttached` and GoatBotChatView shows its standard failed state. The transport wave
/// replaces these bodies with host calls.
public struct ClientGoatBotFullService: GoatBotFullServicing {
    public init() {}

    private func unattached(_ operation: String) -> GoatCoreError {
        .coreBindingNotAttached(operation: operation)
    }

    public func listBots() async throws -> [GoatBotFullBot] { throw unattached("listBots") }
    public func loadChat(botID: String, chatID: String) async throws -> GoatBotChatSnapshot { throw unattached("loadChat") }
    public func chatEvents(botID: String, chatID: String) -> AsyncThrowingStream<GoatBotStreamEvent, any Error> {
        AsyncThrowingStream { $0.finish(throwing: unattached("chatEvents")) }
    }
    public func send(botID: String, chatID: String, text: String, attachments: [ComposerAttachmentItem], clientKey: String) async throws {
        throw unattached("send")
    }
    public func stopTurn(botID: String, chatID: String) async throws { throw unattached("stopTurn") }
    public func resetSession(botID: String, chatID: String) async throws { throw unattached("resetSession") }
    public func resetBotMemory(botID: String) async throws { throw unattached("resetBotMemory") }
    public func respondToApproval(botID: String, chatID: String, requestID: String, decision: GoatBotApprovalDecision) async throws {
        throw unattached("respondToApproval")
    }
    public func openChat(botID: String) async throws -> GoatBotChat { throw unattached("openChat") }
    public func closeChat(botID: String, chatID: String) async throws { throw unattached("closeChat") }
    public func dismissBriefing(botID: String, briefingID: String) async throws { throw unattached("dismissBriefing") }
    public func snoozeBriefingItem(
        botID: String,
        briefingID: String,
        causeKey: String,
        duration: GoatBotSnoozeDuration
    ) async throws {
        throw unattached("snoozeBriefingItem")
    }
    public func muteBriefingItem(botID: String, briefingID: String, causeKey: String) async throws {
        throw unattached("muteBriefingItem")
    }
    public func loadHome(botID: String) async throws -> GoatBotHomeSnapshot { throw unattached("loadHome") }
    public func setRoutineEnabled(botID: String, routineID: String, enabled: Bool) async throws -> GoatBotRoutine {
        throw unattached("setRoutineEnabled")
    }
    public func runRoutineNow(botID: String, routineID: String) async throws { throw unattached("runRoutineNow") }
}

/// The `GoatBot` route (RN `Stack.tsx` GoatBot, pushed from BotsTabScreen.tsx:495-510): GoatBotChatView on the
/// workspace's data source. The preview client gets the preview bot service; any other client gets the shipping
/// service. A member bot id opens that bot once the roster has loaded; no id opens the main bot (the first listed).
public struct GoatBotRouteScreen: View {
    @State private var viewModel: GoatBotFullViewModel
    private let botID: String?

    public init(route: GoatRoute, client: any GoatCoreClientProtocol) {
        if case .goatBot(let botId, _) = route {
            botID = botId
        } else {
            botID = nil
        }
        _viewModel = State(initialValue: GoatBotFullViewModel(service: Self.service(for: client)))
    }

    static func service(for client: any GoatCoreClientProtocol) -> any GoatBotFullServicing {
        client is PreviewGoatCoreClient ? PreviewGoatBotFullService() : ClientGoatBotFullService()
    }

    public var body: some View {
        GoatBotChatView(viewModel: viewModel)
            .onChange(of: viewModel.bots.map(\.id)) { _, ids in
                guard let botID, ids.contains(botID), viewModel.bot?.id != botID else { return }
                viewModel.open(botID: botID)
            }
    }
}
