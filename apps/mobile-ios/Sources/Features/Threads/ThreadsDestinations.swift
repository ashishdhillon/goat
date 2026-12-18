import Foundation

/// Screens the Threads tab opens that other lanes own. Until the shell's `GoatNavigator` lands on the trunk,
/// each is a closure; nil hides the control that would open it (reported in READY).
public struct ThreadsTabDestinations {
    /// RN dock and empty-state New thread: push the new-thread draft (`AdaptiveWorkspaceLayout.tsx:547-566`).
    public var newThread: (@MainActor () -> Void)?
    /// RN `NewTerminalSheet` from the roster and the dock (`WorkspaceRootScreen.tsx:271-274`).
    public var newTerminal: (@MainActor () -> Void)?
    /// RN `openTerminalInThread`: push `ThreadTerminal` (`ThreadsTerminalsView.tsx:350-358`).
    public var openTerminal: (@MainActor (TerminalSessionItem) -> Void)?
    /// RN `onNewThreadOnBranch`: a draft on the thread's branch.
    public var newThreadOnBranch: (@MainActor (ThreadSummary) -> Void)?
    /// RN `threadArrangementOpenAtom`: the Arrange threads sheet.
    public var arrangeThreads: (@MainActor () -> Void)?
    /// RN machine pill: the Machines form sheet (`ThreadListFilters.tsx:356-368,458-471`).
    public var openMachines: @MainActor () -> Void
    /// RN `onAddConnection`: pair a machine ("Scan QR code", "Change hub").
    public var addConnection: @MainActor () -> Void

    public init(
        newThread: (@MainActor () -> Void)? = nil,
        newTerminal: (@MainActor () -> Void)? = nil,
        openTerminal: (@MainActor (TerminalSessionItem) -> Void)? = nil,
        newThreadOnBranch: (@MainActor (ThreadSummary) -> Void)? = nil,
        arrangeThreads: (@MainActor () -> Void)? = nil,
        openMachines: @escaping @MainActor () -> Void,
        addConnection: @escaping @MainActor () -> Void
    ) {
        self.newThread = newThread
        self.newTerminal = newTerminal
        self.openTerminal = openTerminal
        self.newThreadOnBranch = newThreadOnBranch
        self.arrangeThreads = arrangeThreads
        self.openMachines = openMachines
        self.addConnection = addConnection
    }

    /// Today's trunk wiring: the existing machine picker and pairing entry points of the workspace.
    @MainActor
    public static func workspaceDefaults(_ workspace: WorkspaceViewModel) -> ThreadsTabDestinations {
        ThreadsTabDestinations(
            openMachines: { workspace.isMachinePickerPresented = true },
            addConnection: { workspace.presentPairing() }
        )
    }
}
