import SwiftUI

/// Destinations the Library opens. Each is optional: the shell's router (lane S1 `GoatNavigator`) sets them,
/// and until then Library uses the fallbacks noted on each field.
public struct LibraryDestinations {
    /// RN pushes `ProjectFiles` (`LibraryTabScreen.tsx:559-566`). Fallback: the Files browser sheet at the
    /// project's workspace root.
    public var openProjectFiles: ((LibraryProject) -> Void)?
    /// RN pushes `ArtifactViewer` (`LibraryTabScreen.tsx:521-531`). Fallback: a push inside this stack.
    public var openArtifact: ((ArtifactViewerRoute) -> Void)?
    /// RN opens the Library Machines sheet (`FleetSwitcherSheet`, `LibraryTabScreen.tsx:705-719`); a pick
    /// should call `LibraryTabModel.chooseMachine`. Fallback: the shell's machine sheet.
    public var openMachines: (() -> Void)?
    /// RN `openSettings(navigation, "SettingsEnvironmentNew")`. Fallback: the shell's pairing sheet.
    public var addEnvironment: (() -> Void)?

    public init(
        openProjectFiles: ((LibraryProject) -> Void)? = nil,
        openArtifact: ((ArtifactViewerRoute) -> Void)? = nil,
        openMachines: (() -> Void)? = nil,
        addEnvironment: (() -> Void)? = nil
    ) {
        self.openProjectFiles = openProjectFiles
        self.openArtifact = openArtifact
        self.openMachines = openMachines
        self.addEnvironment = addEnvironment
    }
}

/// RN `LibraryTabScreen` (`apps/mobile/src/features/workspace/LibraryTabScreen.tsx`): header with the search
/// toggle, inline search, Files | Memory | Artifacts, the path and machine row, then the segment. No pull
/// to refresh (U1-35). The segment lives on the workspace model so it survives tab switches; it starts on
/// Memory and is not written to disk (`:132`).
public struct LibraryTabView: View {
    private struct FilesSheet: Identifiable {
        let id = UUID()
        let viewModel: FilesBrowserViewModel
    }

    private struct CapabilityKey: Equatable {
        let machineID: String?
        let connected: Bool
    }

    @Environment(\.goatPalette) private var palette
    @Bindable public var workspace: WorkspaceViewModel
    @State private var model: LibraryTabModel
    @State private var filesSheet: FilesSheet?
    @State private var artifactRoute: ArtifactViewerRoute?
    @State private var artifactRefreshKey = 0
    @State private var notice: String?
    private let destinations: LibraryDestinations

    public init(
        workspace: WorkspaceViewModel,
        destinations: LibraryDestinations = LibraryDestinations(),
        machineStore: any LibraryMachineStore = UserDefaultsLibraryMachineStore()
    ) {
        self.workspace = workspace
        self.destinations = destinations
        _model = State(initialValue: LibraryTabModel(store: machineStore))
    }

    private var machines: [MachineSummary] { workspace.snapshot?.machines ?? [] }
    private var activeMachine: MachineSummary? {
        model.activeMachine(in: machines, sharedID: workspace.snapshot?.activeMachine?.id)
    }
    private var libraryClient: any GoatLibraryClientProtocol { GoatLibraryClientResolver.resolve(workspace.client) }
    private var segment: LibrarySegment { workspace.librarySegment }

    public var body: some View {
        let machine = activeMachine
        VStack(spacing: 0) {
            WorkspaceTabHeader(
                accountInitials: workspace.accountInitials,
                trailingSymbol: model.isSearchOpen ? "xmark" : "magnifyingglass",
                trailingAccessibilityLabel: "Filter library",
                onAccountTap: { workspace.presentAccountMenu() },
                onTrailingTap: { withAnimation(.snappy(duration: 0.2)) { model.toggleSearch() } }
            ) {
                Text("Library")
                    .font(GoatTokens.Typography.headerTitle)
                    .foregroundStyle(palette.foreground.color)
            }
            if model.isSearchOpen {
                LibrarySearchField(
                    placeholder: LibraryTabModel.searchPlaceholder(for: segment),
                    accessibilityLabel: LibraryTabModel.searchAccessibilityLabel(for: segment),
                    text: $model.searchQuery
                )
            }
            segmentedControl
            pathRow(machine: machine)
            LibrarySegmentContent(
                segment: segment,
                machine: machine,
                model: model,
                libraryClient: libraryClient,
                artifactsClient: GoatLibraryClientResolver.resolveArtifacts(workspace.client),
                artifactRefreshKey: artifactRefreshKey,
                onSelectSegment: select,
                onOpenProject: openProject,
                onOpenArtifact: openArtifact,
                onAddEnvironment: addEnvironment
            )
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(palette.screen.color)
        .overlay(alignment: .bottom) { noticeToast }
        .sheet(item: $filesSheet) { sheet in
            FilesBrowserView(viewModel: sheet.viewModel)
                .environment(\.goatPalette, palette)
        }
        .navigationDestination(item: $artifactRoute) { route in
            LibraryArtifactViewerHost(
                route: route,
                client: GoatLibraryClientResolver.resolveArtifacts(workspace.client),
                machine: machines.first(where: { $0.id == route.machineID }),
                onDeleted: {
                    artifactRoute = nil
                    notice = "Artifact deleted"
                }
            )
        }
        .onChange(of: artifactRoute) { _, route in
            // RN reloads the list when Library regains focus (`LibraryTabScreen.tsx:136-137`).
            if route == nil { artifactRefreshKey += 1 }
        }
        .task(id: machine?.id) {
            guard let machine else { return }
            await model.loadProjects(machineID: machine.id, client: libraryClient)
        }
        .task(id: CapabilityKey(machineID: machine?.id, connected: machine.map(LibraryTabModel.isConnected) ?? false)) {
            guard let machine else { return }
            await model.loadCapabilities(machineID: machine.id, connected: LibraryTabModel.isConnected(machine), client: libraryClient)
        }
        .task(id: notice) {
            guard notice != nil else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { notice = nil }
        }
    }

    private func select(_ segment: LibrarySegment) {
        withAnimation(.snappy(duration: 0.18)) { workspace.librarySegment = segment }
    }

    /// RN segmented control (`LibraryTabScreen.tsx:376-416`).
    private var segmentedControl: some View {
        HStack(spacing: 4) {
            ForEach(LibrarySegment.allCases) { item in
                let isActive = segment == item
                Button { select(item) } label: {
                    Text(item.rawValue)
                        .font(.subheadline.weight(isActive ? .semibold : .medium))
                        .foregroundStyle(isActive ? palette.foreground.color : palette.foregroundMuted.color)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .background(isActive ? palette.card.color : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.rawValue)
                .accessibilityAddTraits(isActive ? [.isSelected, .isButton] : .isButton)
            }
        }
        .padding(4)
        .background(palette.groupedCard.color)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, GoatTokens.Layout.screenHorizontalPadding)
        .padding(.bottom, 12)
    }

    /// RN path and machine row (`LibraryTabScreen.tsx:418-449`).
    private func pathRow(machine: MachineSummary?) -> some View {
        let chip = LibraryTabModel.machineChip(machineCount: machines.count, chosenLabel: machine?.name)
        return HStack(spacing: 8) {
            Image(systemName: "folder")
                .font(.system(size: 15))
                .foregroundStyle(palette.iconMuted.color)
                .accessibilityHidden(true)
            Text(model.pathLabel(segment: segment, machine: machine))
                .font(.footnote)
                .foregroundStyle(palette.foregroundMuted.color)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            switch chip {
            case .label(let label):
                RNCompactChip(label: label, isGlass: true)
                    .accessibilityIdentifier("library-machine-pill")
            case .opensMachines(let label):
                Button { openMachines() } label: {
                    RNCompactChip(label: label, trailingSymbol: "chevron.down", isGlass: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Library machine, \(label). Double tap to change.")
                .accessibilityIdentifier("library-machine-pill")
            case .addEnvironment:
                Button { addEnvironment() } label: {
                    RNCompactChip(label: "Pair machine", trailingSymbol: "chevron.down", isGlass: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Pair machine")
                .accessibilityIdentifier("library-machine-pill")
            }
        }
        .padding(.horizontal, GoatTokens.Layout.screenHorizontalPadding)
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private var noticeToast: some View {
        if let notice {
            Button { self.notice = nil } label: {
                Text(notice)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(palette.foreground.color)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .workspaceFloatingGlass(palette, in: RoundedRectangle(cornerRadius: 16, style: .continuous), interactive: true, elevated: true)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, GoatTokens.Layout.screenHorizontalPadding)
            .padding(.bottom, 96)
            .transition(.opacity)
            .accessibilityAddTraits(.isStaticText)
        }
    }

    // MARK: - Destinations

    private func openProject(_ project: LibraryProject) {
        if let open = destinations.openProjectFiles { open(project); return }
        let browser = FilesBrowserViewModel(threadID: nil, client: workspace.client)
        browser.currentDirectoryPath = project.workspaceRoot
        filesSheet = FilesSheet(viewModel: browser)
    }

    private func openArtifact(_ route: ArtifactViewerRoute) {
        if let open = destinations.openArtifact { open(route); return }
        artifactRoute = route
    }

    private func openMachines() {
        if let open = destinations.openMachines { open(); return }
        workspace.isMachinePickerPresented = true
    }

    private func addEnvironment() {
        if let add = destinations.addEnvironment { add(); return }
        workspace.presentPairing()
    }
}

/// Owns the viewer model for one pushed route and follows that machine's connection.
struct LibraryArtifactViewerHost: View {
    @State private var model: ArtifactViewerModel
    let machine: MachineSummary?
    let onDeleted: () -> Void

    init(route: ArtifactViewerRoute, client: any GoatArtifactsClientProtocol, machine: MachineSummary?, onDeleted: @escaping () -> Void) {
        _model = State(initialValue: ArtifactViewerModel(route: route, client: client))
        self.machine = machine
        self.onDeleted = onDeleted
    }

    var body: some View {
        ArtifactViewerView(
            model: model,
            connected: machine.map(LibraryTabModel.isConnected) ?? false,
            connecting: machine.map(LibraryTabModel.isConnecting) ?? false,
            onDeleted: onDeleted
        )
    }
}
