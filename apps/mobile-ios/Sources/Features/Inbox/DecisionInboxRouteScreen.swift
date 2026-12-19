import SwiftUI

/// The shipping decision history service. Targets come from the workspace client's machines (RN
/// `savedConnectionsById` / `selectedTargets`, SettingsDecisionInboxRouteScreen.tsx:62-71); GoatCoreClientProtocol has no
/// decision-items call yet, so each machine's list fails closed with `coreBindingNotAttached` and the screen shows its
/// standard per-machine error until the transport lands.
public struct ClientDecisionHistoryService: DecisionHistoryService {
    private let client: any GoatCoreClientProtocol

    public init(client: any GoatCoreClientProtocol) {
        self.client = client
    }

    public func loadTargets() async -> DecisionHistoryTargets {
        guard let snapshot = try? await client.loadWorkspaceSnapshot() else {
            return DecisionHistoryTargets(hasPairedMachines: false, environments: [])
        }
        return DecisionHistoryTargets(
            hasPairedMachines: !snapshot.machines.isEmpty,
            environments: snapshot.machines.map { DecisionHistoryEnvironment(id: $0.id, label: $0.name) }
        )
    }

    public func loadDecisions(environmentID: String, includeClosed: Bool, limit: Int) async throws -> DecisionHistoryPage {
        throw GoatCoreError.coreBindingNotAttached(operation: "loadDecisions(\(environmentID))")
    }
}

/// The `SettingsDecisionInbox` route (RN `navigation.navigate("SettingsDecisionInbox")` from the Inbox clock,
/// InboxTabScreen.tsx:384-387): DecisionHistoryScreenView (#6528) on the workspace's data source. The preview client
/// gets the preview service; any other client gets the shipping one. Pair machine opens Add Environment once that
/// screen is registered.
public struct DecisionInboxRouteScreen: View {
    @State private var viewModel: DecisionHistoryViewModel
    private let navigator: GoatNavigator

    public init(client: any GoatCoreClientProtocol, navigator: GoatNavigator) {
        _viewModel = State(initialValue: DecisionHistoryViewModel(service: Self.service(for: client)))
        self.navigator = navigator
    }

    static func service(for client: any GoatCoreClientProtocol) -> any DecisionHistoryService {
        client is PreviewGoatCoreClient ? PreviewDecisionHistoryService() : ClientDecisionHistoryService(client: client)
    }

    public var body: some View {
        DecisionHistoryScreenView(viewModel: viewModel) {
            guard navigator.canOpen(.settingsEnvironmentNew),
                  let route = GoatRoute.settingsPageRoute(.settingsEnvironmentNew) else { return }
            navigator.openSettings(route)
        }
    }
}
