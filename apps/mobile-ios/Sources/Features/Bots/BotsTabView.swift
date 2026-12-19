import SwiftUI

/// RN BotsTabScreen: header, pinned faces, rows, pair card, offline strip, pending, new-bot sheet.
public struct BotsTabView: View {
    @Environment(\.goatPalette) private var palette
    @Bindable public var workspace: WorkspaceViewModel
    @State private var viewModel: BotsViewModel
    @State private var routes: BotsTabRoutes
    @State private var sheet: NewBotSheetModel?
    @State private var scheduler = TaskBotsRecoveryScheduler()
    @State private var tabMounted = false

    public init(workspace: WorkspaceViewModel) {
        self.workspace = workspace
        _viewModel = State(initialValue: BotsViewModel())
        _routes = State(initialValue: BotsTabRoutes.attached(to: workspace))
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                content
                    .padding(.bottom, 24)
            }
            .scrollIndicators(.hidden)
        }
        .background(palette.screen.color)
        .onAppear {
            tabMounted = true
            syncComputer()
            armRecovery()
        }
        .onDisappear { tabMounted = false }
        .onChange(of: workspace.pendingBotsComposeNonce) { _, _ in
            consumePendingCompose()
        }
        .task { consumePendingCompose() }
        .onChange(of: workspace.snapshot?.activeMachine?.id) { _, machineID in
            viewModel.computerID = machineID ?? ""
            if let sheet, sheet.openedOnMachineID != viewModel.computerID {
                self.sheet = nil
            }
            armRecovery()
        }
        .onChange(of: recoveryOffer) { _, _ in
            armRecovery()
        }
        .sheet(item: $sheet) { model in
            NewBotSheet(model: model, onCancel: { sheet = nil }) {
                Task { await submit(model) }
            }
            .environment(\.goatPalette, palette)
        }
        .alert(
            newBotAlert?.title ?? "New bot",
            isPresented: Binding(
                get: { newBotAlert != nil },
                set: { if !$0 { newBotAlert = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(newBotAlert?.message ?? "")
        }
    }

    private var header: some View {
        let machines = workspace.snapshot?.machines ?? []
        return WorkspaceTabHeader(
            accountInitials: workspace.accountInitials,
            trailingSymbol: "plus",
            trailingAccessibilityLabel: "New bot",
            onAccountTap: { workspace.presentAccountMenu() },
            onTrailingTap: openNewBot
        ) {
            WorkspaceMachinePill(
                machine: workspace.snapshot?.activeMachine,
                machines: machines,
                needsYouCount: workspace.needsYouCount
            ) {
                if machines.isEmpty {
                    routes.openAddEnvironment()
                } else {
                    routes.openMachines()
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch bodyState {
        case .pending(let pending):
            BotsPendingSkeleton(bodyState: pending, showRecovery: viewModel.recoveryVisible) {
                recover(pending.recovery)
            }
        case .pairCard:
            BotsPairCard { routes.openAddEnvironment() }
        case .roster(let strip):
            if let bots = workspace.snapshot?.bots {
                let entries = BotRosterEntry.entries(from: bots)
                let sections = viewModel.sections(for: bots)
                BotsRosterColumn(
                    botsByID: Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
                        bots.first { $0.id == entry.id }.map { (entry.id, $0) }
                    }),
                    sections: sections,
                    onlyBot: bots.count == 1,
                    showAll: viewModel.showAllUnpinned,
                    onOpen: { open($0) },
                    onPin: { viewModel.pin(botID: $0.id, in: bots) },
                    onUnpin: { viewModel.unpin(botID: $0.id, in: bots) },
                    onToggleMore: { viewModel.toggleShowAll() }
                )
            }
            if let strip {
                BotsConnectionCard(strip: strip) { recover(strip.recovery) }
            }
        }
    }

    private var bodyState: BotsBodyState {
        let snapshot = workspace.snapshot
        let machines = snapshot?.machines ?? []
        let online = machines.filter { $0.status == .online }.count
        let active = snapshot?.activeMachine
        let phase: BotsBodyInput.Phase
        let hasSnapshot: Bool
        switch workspace.loadState {
        case .idle:
            phase = .idle
            hasSnapshot = false
        case .loading:
            phase = .loading
            hasSnapshot = snapshot != nil
        case .loaded:
            phase = .loaded
            hasSnapshot = true
        case .failed(let message):
            phase = .failed(message)
            hasSnapshot = snapshot != nil
        }
        return BotsBodyState.resolve(
            BotsBodyInput(
                phase: phase,
                hasSnapshot: hasSnapshot,
                machineCount: machines.count,
                onlineCount: online,
                activeMachineName: active?.name,
                activeMachineOnline: active?.status == .online,
                retryPossible: false
            )
        )
    }

    private var recoveryOffer: BotsRecoveryControl? {
        if case .pending(let pending) = bodyState { return pending.recovery }
        return nil
    }

    private func armRecovery() {
        viewModel.armRecovery(delaySeconds: recoveryOffer?.delaySeconds, using: scheduler)
    }

    private func syncComputer() {
        viewModel.computerID = workspace.snapshot?.activeMachine?.id ?? ""
    }

    private func consumePendingCompose() {
        guard workspace.consumePendingBotsComposeRequest() else { return }
        let bots = workspace.snapshot?.bots ?? []
        let mainID = BotRosterEntry.entries(from: bots).first(where: { $0.kind == .main })?.id
        guard let main = bots.first(where: { $0.id == mainID }) else {
            if routes.canOpenGoatBot() { routes.openGoatBot(BotsDockRoute.goatBotID) }
            return
        }
        openBot(main, isMain: true)
    }

    private func openNewBot() {
        let machines = workspace.snapshot?.machines ?? []
        let active = workspace.snapshot?.activeMachine
        let loadingCatalog: Bool
        switch workspace.loadState {
        case .idle, .loading:
            loadingCatalog = workspace.snapshot == nil && machines.isEmpty
        default:
            loadingCatalog = false
        }
        let syncing: Bool
        if case .pending = bodyState { syncing = true } else { syncing = false }
        let outcome = BotsNewBotGate.evaluate(
            BotsNewBotContext(
                loadingCatalog: loadingCatalog,
                hasMachine: !machines.isEmpty,
                syncing: syncing,
                activeMachineID: active?.id,
                activeMachineName: active?.name,
                activeMachineOnline: active?.status == .online
            )
        )
        switch outcome {
        case .ignore:
            break
        case .openAddEnvironment:
            routes.openAddEnvironment()
        case .alert(let title, let message):
            newBotAlert = NewBotAlert(title: title, message: message)
        case .present(let machineID):
            let online = machines.filter { $0.status == .online }.map {
                NewBotSheetModel.MachineChoice(id: $0.id, name: $0.name)
            }
            sheet = NewBotSheetModel(
                openedOnMachineID: machineID,
                machineName: active?.name ?? machineID,
                onlineMachines: online,
                takenNames: (workspace.snapshot?.bots ?? []).map(\.name)
            )
        }
    }

    @State private var newBotAlert: NewBotAlert?

    private func open(_ entry: BotRosterEntry) {
        guard let bot = workspace.snapshot?.bots.first(where: { $0.id == entry.id }) else { return }
        openBot(bot, isMain: entry.kind == .main)
    }

    private func openBot(_ bot: BotRosterItem, isMain: Bool) {
        switch BotTapTarget.resolve(
            goatBotAvailable: routes.canOpenGoatBot(),
            isMain: isMain,
            botID: bot.id,
            conversationThreadID: bot.activeThreadID
        ) {
        case .goatBot(let botID):
            routes.openGoatBot(botID)
        case .conversation(let threadID):
            routes.openThread(threadID, workspace.resolvedMachineID(for: bot, threadID: threadID) ?? "")
        case .none:
            break
        }
    }

    private func recover(_ recovery: BotsRecoveryControl?) {
        guard let recovery else { return }
        switch recovery.kind {
        case .retry:
            Task { await routes.refresh() }
        case .manageMachines:
            routes.openMachinesSettings?()
        }
    }

    private func submit(_ model: NewBotSheetModel) async {
        let openedOn = model.openedOnMachineID
        let tapped = BotsScreenLocation(workspace.navigator)
        guard let outcome = await model.submit(using: routes.createBot) else { return }
        guard case .success(let result) = outcome else { return }
        // A sheet closes only itself: a late answer for an older sheet leaves a newer one open
        // (BotsTabScreen.tsx:976-977).
        if sheet === model { sheet = nil }
        switch NewBotCreateRouting.open(
            tabMounted: tabMounted && BotsScreenLocation(workspace.navigator) == tapped,
            activeMachineID: workspace.snapshot?.activeMachine?.id,
            openedOnMachineID: openedOn,
            resultMachineID: result.machineID,
            botID: result.botID,
            sessionThreadID: result.sessionThreadID
        ) {
        case .goatBot(let botID):
            routes.openGoatBot(botID)
        case .thread(let threadID, let machineID):
            routes.openThread(threadID, machineID)
        case .none:
            break
        }
    }
}

private struct NewBotAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}
