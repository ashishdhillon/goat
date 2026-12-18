import Foundation
import Observation

/// Thin presentation load state following UX-STATE-01 (explicit loading, loaded, and recoverable error states).
public enum WorkspaceLoadState: Sendable, Equatable {
    case idle
    case loading
    case loaded(WorkspaceSnapshot)
    case failed(String)
}

/// Root coordinator ViewModel owning the 4 workspace tabs, startup protected-data gating,
/// Keychain cutover migration status, biometric approval gate, appearance theme preference,
/// generation-checked machine transitions, and stable machine-scoped per-thread detail ViewModels.
@Observable
@MainActor
public final class WorkspaceViewModel {
    private struct ThreadDetailKey: Hashable {
        let machineID: String?
        let threadID: String
    }

    public let client: any GoatCoreClientProtocol
    public let identity: GoatAppIdentity
    public let protectedDataGate: ProtectedDataGate?
    public let cutoverGate: BootstrapCutoverGate?
    public let biometricAuthorizer: any BiometricApprovalAuthorizer
    public let m4bClients: M4BParityClients
    public let m4cServices: M4CServiceContainer

    public var migrator: LegacyExpoSecureStoreMigrator? {
        cutoverGate?.migrator
    }

    public var selectedTab: WorkspaceTab = .threads
    public var selectedThread: HostScopedThreadID?
    public var selectedThreadID: String? {
        get { selectedThread?.threadID }
        set {
            if let newValue {
                let machine = selectedThread?.machineID
                    ?? snapshot?.threads.first(where: { $0.id == newValue })?.machineID
                    ?? snapshot?.activeMachine?.id
                    ?? ""
                selectedThread = HostScopedThreadID(machineID: machine, threadID: newValue)
            } else {
                selectedThread = nil
            }
        }
    }
    public var selectedThreadMachineID: String? {
        get {
            guard let id = selectedThread?.machineID, !id.isEmpty else { return nil }
            return id
        }
        set {
            guard let threadID = selectedThread?.threadID else { return }
            selectedThread = HostScopedThreadID(machineID: newValue ?? "", threadID: threadID)
        }
    }
    public var activeM4ARoute: M4ARoute?
    public var activeM4BRoute: M4BRoute?
    public var activeM4CRoute: M4CRoute?
    public var pendingPairingURLFromDeepLink: String?
    public var isPairingSheetPresented: Bool = false
    public var isMachinePickerPresented: Bool = false
    public var appearancePreference: AppearancePreference = .system
    public private(set) var loadState: WorkspaceLoadState = .idle
    public private(set) var cutoverState: KeychainCutoverMigrationState = .idle
    public private(set) var connectionBannerMessage: String?

    private var detailViewModels: [ThreadDetailKey: ThreadDetailViewModel] = [:]
    private var workspaceGeneration: UInt64 = 0

    public init(
        client: any GoatCoreClientProtocol,
        identity: GoatAppIdentity = .current(),
        protectedDataGate: ProtectedDataGate? = nil,
        cutoverGate: BootstrapCutoverGate? = nil,
        migrator: LegacyExpoSecureStoreMigrator? = nil,
        biometricAuthorizer: (any BiometricApprovalAuthorizer)? = nil,
        m4bClients: M4BParityClients? = nil,
        m4cServices: M4CServiceContainer? = nil
    ) {
        let resolvedGate = cutoverGate ?? migrator.map { BootstrapCutoverGate(migrator: $0) }
        self.cutoverGate = resolvedGate
        if let resolvedGate {
            self.client = CutoverGatedGoatCoreClient(underlying: client, cutoverGate: resolvedGate)
        } else {
            self.client = client
        }
        self.identity = identity
        self.protectedDataGate = protectedDataGate
        #if canImport(LocalAuthentication)
        let resolvedBiometric: any BiometricApprovalAuthorizer = biometricAuthorizer ?? LocalAuthenticationBiometricAuthorizer()
        #else
        let resolvedBiometric: any BiometricApprovalAuthorizer = biometricAuthorizer ?? FailClosedBiometricAuthorizer()
        #endif
        self.biometricAuthorizer = resolvedBiometric
        let metricsProvider = client as? any FfiMetricsProvider
        #if DEBUG
        let defaultM4B = M4BParityClients.preview()
        let defaultM4C = M4CServiceContainer(
            settings: PreviewSettingsService(),
            machines: PreviewMachinesService(),
            fleetControl: PreviewFleetControlService(),
            notifications: PreviewNotificationsService(),
            diagnostics: PreviewDiagnosticsService(ffiMetricsProvider: metricsProvider),
            biometricAuthorizer: resolvedBiometric,
            identity: identity
        )
        #else
        let defaultM4B = M4BParityClients.unconfigured(cutoverGate: resolvedGate)
        let defaultM4C = M4CServiceContainer(
            settings: UnconfiguredSettingsService(),
            machines: UnconfiguredMachinesService(),
            fleetControl: UnconfiguredFleetControlService(),
            notifications: UnconfiguredNotificationsService(),
            diagnostics: LiveDiagnosticsService(ffiMetricsProvider: metricsProvider),
            biometricAuthorizer: resolvedBiometric,
            identity: identity
        )
        #endif
        self.m4bClients = m4bClients ?? defaultM4B
        let baseM4C = m4cServices ?? defaultM4C
        self.m4cServices = resolvedGate.map { baseM4C.cutoverGated(using: $0) } ?? baseM4C
    }

    /// True whenever a startup Keychain cutover gate is configured and has not yet succeeded.
    public var isBlockedByCutover: Bool {
        guard cutoverGate != nil else { return false }
        switch cutoverState {
        case .completed:
            return false
        case .idle, .waitingForDeviceUnlock, .migrating, .postponed, .failed:
            return true
        }
    }

    public var snapshot: WorkspaceSnapshot? {
        if case .loaded(let snapshot) = loadState {
            return snapshot
        }
        return nil
    }

    public var needsYouCount: Int {
        snapshot?.needsYouCount ?? 0
    }

    public var accountInitials: String {
        snapshot?.accountInitials ?? "G"
    }

    /// Returns a stable `ThreadDetailViewModel` scoped by the thread's owning machine + thread ID
    /// so opening threads across multiple hosts (e.g., All Hosts filter) loads the right host,
    /// while switching or removing machines never reuses stale thread context.
    public func detailViewModel(for threadID: String, machineID explicitMachineID: String? = nil) -> ThreadDetailViewModel {
        let nonEmptyExplicit = explicitMachineID.flatMap { $0.isEmpty ? nil : $0 }
        let threadMachine = snapshot?.threads.first(where: { $0.id == threadID })?.machineID
        let nonEmptyThreadMachine = threadMachine.flatMap { $0.isEmpty ? nil : $0 }
        let resolvedMachineID = nonEmptyExplicit
            ?? (selectedThreadID == threadID ? selectedThreadMachineID : nil)
            ?? nonEmptyThreadMachine
            ?? snapshot?.activeMachine?.id
        let key = ThreadDetailKey(machineID: resolvedMachineID, threadID: threadID)
        if let existing = detailViewModels[key] {
            return existing
        }
        let created = ThreadDetailViewModel(
            threadID: threadID,
            machineID: resolvedMachineID,
            client: client,
            biometricAuthorizer: biometricAuthorizer
        )
        detailViewModels[key] = created
        return created
    }

    public func refresh() async {
        workspaceGeneration &+= 1
        let requestGen = workspaceGeneration
        let previousMachineID = snapshot?.activeMachine?.id

        if case .idle = loadState {
            loadState = .loading
        }
        do {
            if let protectedDataGate {
                try await protectedDataGate.waitUntilAvailable()
            }
            if let cutoverGate {
                let (bootstrapState, uiState) = await cutoverGate.awaitMigration(waitForUnlock: false)
                guard requestGen == workspaceGeneration else { return }
                cutoverState = uiState
                // Block client startup whenever cutover migration is incomplete or failed.
                guard bootstrapState.allowsClientStartup else {
                    switch uiState {
                    case .waitingForDeviceUnlock:
                        loadState = .failed("Unlock your iPhone to complete Keychain cutover migration.")
                    case .postponed(let report):
                        loadState = .failed(report.summaryText)
                    case .failed(let message):
                        loadState = .failed(message)
                    default:
                        loadState = .failed("Keychain cutover migration must complete before connecting.")
                    }
                    return
                }
            }
            let next = try await client.loadWorkspaceSnapshot()
            guard requestGen == workspaceGeneration else { return }
            applySnapshot(next, previousMachineID: previousMachineID)
        } catch is CancellationError {
            if requestGen == workspaceGeneration, case .loading = loadState {
                loadState = .idle
            }
            return
        } catch {
            guard requestGen == workspaceGeneration else { return }
            loadState = .failed(error.localizedDescription)
        }
    }

    public func retryCutoverMigration() async {
        guard let cutoverGate else { return }
        cutoverState = .migrating
        let (bootstrapState, uiState) = await cutoverGate.awaitMigration(waitForUnlock: true)
        cutoverState = uiState
        if bootstrapState.allowsClientStartup {
            await refresh()
        } else if case .failed(let message) = uiState {
            loadState = .failed(message)
        }
    }

    public func selectMachine(id: String) async {
        workspaceGeneration &+= 1
        let requestGen = workspaceGeneration
        let previousMachineID = snapshot?.activeMachine?.id
        do {
            let next = try await client.selectMachine(id: id)
            guard requestGen == workspaceGeneration else { return }
            applySnapshot(next, previousMachineID: previousMachineID)
            isMachinePickerPresented = false
        } catch let error as GoatCoreError {
            guard requestGen == workspaceGeneration else { return }
            if case .authExpired = error {
                connectionBannerMessage = error.localizedDescription
            } else {
                loadState = .failed(error.localizedDescription)
            }
        } catch {
            guard requestGen == workspaceGeneration else { return }
            loadState = .failed(error.localizedDescription)
        }
    }

    public func reconnectMachine(id: String) async {
        do {
            _ = try await client.reconnectMachine(id: id)
            await refresh()
        } catch {
            connectionBannerMessage = error.localizedDescription
        }
    }

    public func removeMachine(id: String) async {
        workspaceGeneration &+= 1
        let requestGen = workspaceGeneration
        let previousMachineID = snapshot?.activeMachine?.id
        do {
            let next = try await client.removeMachine(id: id)
            guard requestGen == workspaceGeneration else { return }
            detailViewModels = detailViewModels.filter { $0.key.machineID != id }
            applySnapshot(next, previousMachineID: previousMachineID)
        } catch {
            guard requestGen == workspaceGeneration else { return }
            connectionBannerMessage = error.localizedDescription
        }
    }

    public func resolveDecision(id: String, action: InboxDecisionAction) async {
        guard let item = snapshot?.inboxItems.first(where: { $0.id == id }) else {
            connectionBannerMessage = "Cannot resolve unknown decision \(id)."
            return
        }
        if action == .approve && item.requiresBiometricApproval {
            let authOutcome = await biometricAuthorizer.authorizeApproval(
                reason: "Authenticate to approve: \(item.title)"
            )
            switch authOutcome {
            case .authorized:
                break
            case .cancelled:
                connectionBannerMessage = "Approval cancelled."
                return
            case .denied(let reason), .unavailable(let reason):
                connectionBannerMessage = reason
                return
            }
            // Revalidate against live snapshot after biometric prompt before dispatching resolution.
            do {
                let liveSnapshot = try await client.loadWorkspaceSnapshot()
                guard liveSnapshot.inboxItems.first(where: { $0.id == id }) == item else {
                    connectionBannerMessage = "Decision \(id) changed or was already resolved before approval completed."
                    return
                }
            } catch {
                connectionBannerMessage = error.localizedDescription
                return
            }
        }
        do {
            try await client.resolveDecision(decisionID: id, action: action)
            await refresh()
        } catch {
            loadState = .failed(error.localizedDescription)
        }
    }

    public func openThread(id: String, machineID: String? = nil) {
        let nonEmptyExplicit = machineID.flatMap { $0.isEmpty ? nil : $0 }
        let threadMachine = snapshot?.threads.first(where: { $0.id == id })?.machineID
        let nonEmptyThreadMachine = threadMachine.flatMap { $0.isEmpty ? nil : $0 }
        let resolvedMachineID = nonEmptyExplicit
            ?? nonEmptyThreadMachine
            ?? snapshot?.activeMachine?.id
            ?? ""
        selectedThread = HostScopedThreadID(machineID: resolvedMachineID, threadID: id)
    }

    public func openThread(_ scoped: HostScopedThreadID) {
        openThread(id: scoped.threadID, machineID: scoped.machineID.isEmpty ? nil : scoped.machineID)
    }

    public func openM4A(_ route: M4ARoute) {
        guard !isBlockedByCutover else { return }
        activeM4BRoute = nil
        activeM4CRoute = nil
        activeM4ARoute = route
    }

    public func openM4B(_ route: M4BRoute) {
        guard !isBlockedByCutover else { return }
        activeM4ARoute = nil
        activeM4CRoute = nil
        activeM4BRoute = route
    }

    public func openM4C(_ route: M4CRoute) {
        guard !isBlockedByCutover else { return }
        activeM4ARoute = nil
        activeM4BRoute = nil
        activeM4CRoute = route
    }

    @discardableResult
    public func handleDeepLink(_ url: URL) -> Bool {
        guard let destination = GoatDeepLinkRouter.resolve(url: url) else {
            return false
        }
        switch destination {
        case .pairing(let rawURL):
            pendingPairingURLFromDeepLink = rawURL
            presentPairing()
        case .thread(let scoped):
            selectedTab = .threads
            openThread(scoped)
        case .tab(let tab):
            selectedTab = tab
        case .m4a(let route):
            openM4A(route)
        case .m4b(let route):
            openM4B(route)
        case .m4c(let route):
            openM4C(route)
        }
        return true
    }

    public func presentPairing() {
        guard !isBlockedByCutover else { return }
        isPairingSheetPresented = true
    }

    public func applyAppearance(_ preference: AppearancePreference) {
        appearancePreference = preference
    }

    private func applySnapshot(_ next: WorkspaceSnapshot, previousMachineID: String?) {
        loadState = .loaded(next)
        connectionBannerMessage = nil
        let validMachineIDs = Set(next.machines.map(\.id))
        let nextMachineID = next.activeMachine?.id
        if previousMachineID != nextMachineID {
            selectedThreadID = nil
            selectedThreadMachineID = nil
        } else if let selectedMachine = selectedThreadMachineID, !validMachineIDs.contains(selectedMachine) {
            selectedThreadID = nil
            selectedThreadMachineID = nil
        }
        detailViewModels = detailViewModels.filter { key, _ in
            guard let machineID = key.machineID else { return true }
            return validMachineIDs.contains(machineID)
        }
    }
}
