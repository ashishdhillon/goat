import SwiftUI

public struct LibraryTabView: View {
    @Environment(\.goatPalette) private var palette
    @Bindable public var workspace: WorkspaceViewModel
    @State private var viewModel = LibraryViewModel()
    @State private var activeDevSheet: ThreadDevSurfaceSheet?
    @State private var pendingSheetAfterDismiss: ThreadDevSurfaceSheet?

    public init(workspace: WorkspaceViewModel) {
        self.workspace = workspace
    }

    public var body: some View {
        VStack(spacing: 0) {
            WorkspaceTabHeader(
                accountInitials: workspace.accountInitials,
                trailingSymbol: "plus",
                trailingAccessibilityLabel: "Pair new machine",
                onAccountTap: { workspace.isMachinePickerPresented = true },
                onTrailingTap: { workspace.presentPairing() }
            ) {
                Text("Library")
                    .font(GoatTokens.Typography.headerTitle)
                    .foregroundStyle(palette.foreground.color)
            }

            Divider().overlay(palette.border.color)

            ScrollView {
                VStack(alignment: .leading, spacing: GoatTokens.Layout.sectionSpacing) {
                    if let error = viewModel.actionErrorMessage {
                        Text(error)
                            .font(GoatTokens.Typography.caption)
                            .foregroundStyle(palette.danger.color)
                    }

                    ConnectedMachinesSettingsCard(
                        machines: workspace.snapshot?.machines ?? [],
                        activeMachineID: workspace.snapshot?.activeMachine?.id,
                        onManageHosts: { workspace.isMachinePickerPresented = true },
                        onPairNew: { workspace.presentPairing() }
                    )

                    if let sections = workspace.snapshot?.librarySections, !sections.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Workspace library")
                                .font(GoatTokens.Typography.sectionTitle)
                                .foregroundStyle(palette.foregroundMuted.color)
                                .padding(.horizontal, 4)

                            ForEach(sections) { section in
                                libraryRow(section)
                            }
                        }
                    }

                    m4aDeveloperSurfacesSection
                    m4bParitySurfacesSection
                    m4cSystemSurfacesSection

                    settingsContent
                }
                .padding(GoatTokens.Layout.screenHorizontalPadding)
            }
            .refreshable {
                await workspace.refresh()
                await viewModel.load(using: workspace.client, identity: workspace.identity)
            }
        }
        .background(palette.screen.color)
        .sheet(
            item: $activeDevSheet,
            onDismiss: {
                if let next = pendingSheetAfterDismiss {
                    pendingSheetAfterDismiss = nil
                    activeDevSheet = next
                }
            }
        ) { sheet in
            Group {
                switch sheet {
                case .diff(let vm):
                    DiffViewerView(viewModel: vm)
                case .files(let vm):
                    FilesBrowserView(viewModel: vm)
                case .terminal(let vm):
                    TerminalView(viewModel: vm)
                case .pullRequests(let vm):
                    PullRequestsView(
                        viewModel: vm,
                        onJumpToDiff: { _ in
                            pendingSheetAfterDismiss = .diff(
                                DiffViewerViewModel(
                                    threadID: workspace.selectedThreadID,
                                    initialScope: .branchBase,
                                    client: workspace.client
                                )
                            )
                        }
                    )
                }
            }
            .environment(\.goatPalette, palette)
        }
        .task {
            if case .idle = viewModel.settingsState {
                await viewModel.load(using: workspace.client, identity: workspace.identity)
                if let savedAppearance = viewModel.settings?.appearance {
                    workspace.applyAppearance(savedAppearance)
                }
            }
        }
    }

    @ViewBuilder
    private var settingsContent: some View {
        switch viewModel.settingsState {
        case .idle, .loading:
            GoatLoadingSkeletonView(label: "Loading device settings", rowCount: 2)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 10) {
                Text("Device settings offline")
                    .font(GoatTokens.Typography.rowTitle)
                    .foregroundStyle(palette.foreground.color)
                Text(message)
                    .font(GoatTokens.Typography.caption)
                    .foregroundStyle(palette.foregroundMuted.color)
                GoatPrimaryButton("Retry") {
                    Task { await viewModel.load(using: workspace.client, identity: workspace.identity) }
                }
            }
            .padding(GoatTokens.Layout.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .goatCardStyle(palette)
        case .loaded(let settings):
            NotificationPrivacySettingsCard(selectedMode: settings.notificationPrivacy) { mode in
                Task { await viewModel.updateNotificationPrivacy(mode, using: workspace.client) }
            }

            AppearanceSettingsCard(selectedPreference: settings.appearance) { pref in
                Task {
                    if let saved = await viewModel.updateAppearance(pref, using: workspace.client) {
                        workspace.applyAppearance(saved)
                    }
                }
            }

            StorageAndCacheCard(
                storage: settings.storage,
                clearState: viewModel.cacheClearState
            ) {
                Task { await viewModel.clearVolatileCache(using: workspace.client) }
            }

            DiagnosticsAndBuildCard(
                diagnostics: settings.diagnostics,
                cutoverState: workspace.cutoverState
            ) {
                Task { await workspace.retryCutoverMigration() }
            }
        }
    }

    private var m4aDeveloperSurfacesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Developer tools")
                .font(GoatTokens.Typography.sectionTitle)
                .foregroundStyle(palette.foregroundMuted.color)
                .padding(.horizontal, 4)

            ForEach(M4ARouteRegistry.descriptors) { descriptor in
                routeEntryRow(
                    title: descriptor.title,
                    subtitle: descriptor.subtitle,
                    sfSymbol: descriptor.sfSymbol
                ) {
                    openM4ASheet(descriptor.route)
                }
            }
        }
    }

    private var m4bParitySurfacesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Workspace tools")
                .font(GoatTokens.Typography.sectionTitle)
                .foregroundStyle(palette.foregroundMuted.color)
                .padding(.horizontal, 4)

            ForEach(M4BRouteRegistry.descriptors) { descriptor in
                routeEntryRow(
                    title: descriptor.title,
                    subtitle: descriptor.subtitle,
                    sfSymbol: descriptor.sfSymbol
                ) {
                    workspace.openM4B(descriptor.route)
                }
            }
        }
    }

    private var m4cSystemSurfacesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("System & diagnostics")
                .font(GoatTokens.Typography.sectionTitle)
                .foregroundStyle(palette.foregroundMuted.color)
                .padding(.horizontal, 4)

            ForEach(M4CRouteRegistry.allRoutes) { route in
                routeEntryRow(
                    title: route.title,
                    subtitle: m4cSubtitle(for: route),
                    sfSymbol: route.sfSymbol
                ) {
                    workspace.openM4C(route)
                }
            }
        }
    }

    private func m4cSubtitle(for route: M4CRoute) -> String {
        switch route {
        case .settings: return "Appearance, privacy, voice & biometric approvals"
        case .machines: return "Paired hosts, direct LAN, Tailscale & Pen routes"
        case .fleetControl: return "Bot schedules, pause/resume & run overrides"
        case .notifications: return "Quiet hours, privacy filters & recent alerts"
        case .diagnostics: return "M1-INT FFI telemetry, cache health & redacted export"
        }
    }

    private func openM4ASheet(_ route: M4ARoute) {
        switch route {
        case .diffViewer:
            activeDevSheet = .diff(
                DiffViewerViewModel(
                    threadID: workspace.selectedThreadID,
                    initialScope: .workingTree,
                    client: workspace.client
                )
            )
        case .filesBrowser:
            activeDevSheet = .files(
                FilesBrowserViewModel(
                    threadID: workspace.selectedThreadID,
                    client: workspace.client
                )
            )
        case .terminal:
            activeDevSheet = .terminal(
                TerminalViewModel(
                    threadID: workspace.selectedThreadID,
                    client: workspace.client
                )
            )
        case .pullRequests:
            activeDevSheet = .pullRequests(PullRequestsViewModel(client: workspace.client))
        }
    }

    private func routeEntryRow(
        title: String,
        subtitle: String,
        sfSymbol: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: sfSymbol)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(palette.icon.color)
                    .frame(width: 36, height: 36)
                    .background(palette.groupedCard.color)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(GoatTokens.Typography.rowTitle)
                        .foregroundStyle(palette.foreground.color)
                    Text(subtitle)
                        .font(GoatTokens.Typography.caption)
                        .foregroundStyle(palette.foregroundMuted.color)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.iconMuted.color)
            }
            .padding(GoatTokens.Layout.cardPadding)
            .frame(minHeight: GoatTokens.Layout.minTouchTarget)
            .goatCardStyle(palette)
        }
        .buttonStyle(.plain)
    }

    private func libraryRow(_ section: LibrarySectionSummary) -> some View {
        Button {
            switch section.id {
            case "pull-requests":
                openM4ASheet(.pullRequests)
            case "diff-viewer":
                openM4ASheet(.diffViewer)
            case "files-browser":
                openM4ASheet(.filesBrowser)
            case "terminal":
                openM4ASheet(.terminal)
            case "notes":
                workspace.openM4B(.notes)
            case "artifacts":
                workspace.openM4B(.mediaStudio)
            case "archive":
                workspace.selectedTab = .threads
            default:
                if let m4b = M4BRouteRegistry.resolve(path: "m4b/\(section.id)") {
                    workspace.openM4B(m4b)
                } else if let m4c = M4CRouteRegistry.resolve(uriOrPath: "/m4c/\(section.id)") {
                    workspace.openM4C(m4c)
                }
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: section.sfSymbol)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(palette.icon.color)
                    .frame(width: 36, height: 36)
                    .background(palette.groupedCard.color)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(section.title)
                        .font(GoatTokens.Typography.rowTitle)
                        .foregroundStyle(palette.foreground.color)
                    Text(section.subtitle)
                        .font(GoatTokens.Typography.caption)
                        .foregroundStyle(palette.foregroundMuted.color)
                }

                Spacer(minLength: 8)

                Text("\(section.itemCount)")
                    .font(GoatTokens.Typography.caption)
                    .foregroundStyle(palette.foregroundMuted.color)
                    .goatTabularDigits()

                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.iconMuted.color)
            }
            .padding(GoatTokens.Layout.cardPadding)
            .frame(minHeight: GoatTokens.Layout.minTouchTarget)
            .goatCardStyle(palette)
        }
        .buttonStyle(.plain)
    }
}
