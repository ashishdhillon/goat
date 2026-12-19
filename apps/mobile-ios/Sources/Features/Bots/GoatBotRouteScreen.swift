import SwiftUI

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
        client is PreviewGoatCoreClient ? PreviewGoatBotFullService() : ClientGoatBotFullService(client: client)
    }

    public var body: some View {
        GoatBotChatView(viewModel: viewModel)
            .onChange(of: viewModel.bots.map(\.id)) { _, ids in
                guard let botID, ids.contains(botID), viewModel.bot?.id != botID else { return }
                viewModel.open(botID: botID)
            }
    }
}
