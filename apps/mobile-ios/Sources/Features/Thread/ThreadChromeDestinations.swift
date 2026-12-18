import Foundation

/// Where the thread chrome's controls lead. The thread screen presents nothing from other features itself:
/// the shell's navigator fills these in. A nil closure leaves its control out, so nothing is ever a dead button.
@MainActor
public struct ThreadChromeDestinations {
    /// Push `ThreadReview` (RN `Stack.tsx:925-928`).
    public var openReview: (() -> Void)?
    /// Form sheet `GitOverview`, detent 0.55 with grabber (RN `Stack.tsx:1012-1020`).
    public var openGitOverview: (() -> Void)?
    /// Push `ThreadFiles` (RN `Stack.tsx:950-956`); the iPad split view opens the files inspector.
    public var openFiles: (() -> Void)?
    /// Push `ThreadTerminal`, optionally on one terminal (RN `Stack.tsx:893-896`).
    public var openTerminal: ((String?) -> Void)?
    public var openNewTerminal: (() -> Void)?
    /// Asks to close these terminals; the destination confirms (RN `ThreadGitControls.tsx:126-127`).
    public var closeTerminals: (([String]) -> Void)?
    /// Runs a project script and opens its terminal (RN `ThreadRouteScreen.tsx:930-950`).
    public var runProjectScript: ((String) -> Void)?
    /// Opens the branch's open change request (RN `useOpenPullRequest`).
    public var openChangeRequest: ((String) -> Void)?
    public var pullBranch: (() -> Void)?
    public var runGitAction: ((ThreadGitStackedAction) -> Void)?
    /// Default-branch confirmation (RN `GitConfirm` route).
    public var confirmGitAction: ((ThreadGitStackedAction) -> Void)?
    public var mergeBack: (() -> Void)?
    /// Copies the thread chip (RN `copyThreadShell`, composer-context clipboard).
    public var copyThread: (() -> Void)?
    public var openSideChat: (() -> Void)?
    public var backToMainThread: (() -> Void)?
    public var archiveSideChat: (() -> Void)?
    public var openComputerUseHistory: (() -> Void)?
    public var followThread: (() -> Void)?
    public var stopFollowing: (() -> Void)?

    public init(
        openReview: (() -> Void)? = nil,
        openGitOverview: (() -> Void)? = nil,
        openFiles: (() -> Void)? = nil,
        openTerminal: ((String?) -> Void)? = nil,
        openNewTerminal: (() -> Void)? = nil,
        closeTerminals: (([String]) -> Void)? = nil,
        runProjectScript: ((String) -> Void)? = nil,
        openChangeRequest: ((String) -> Void)? = nil,
        pullBranch: (() -> Void)? = nil,
        runGitAction: ((ThreadGitStackedAction) -> Void)? = nil,
        confirmGitAction: ((ThreadGitStackedAction) -> Void)? = nil,
        mergeBack: (() -> Void)? = nil,
        copyThread: (() -> Void)? = nil,
        openSideChat: (() -> Void)? = nil,
        backToMainThread: (() -> Void)? = nil,
        archiveSideChat: (() -> Void)? = nil,
        openComputerUseHistory: (() -> Void)? = nil,
        followThread: (() -> Void)? = nil,
        stopFollowing: (() -> Void)? = nil
    ) {
        self.openReview = openReview
        self.openGitOverview = openGitOverview
        self.openFiles = openFiles
        self.openTerminal = openTerminal
        self.openNewTerminal = openNewTerminal
        self.closeTerminals = closeTerminals
        self.runProjectScript = runProjectScript
        self.openChangeRequest = openChangeRequest
        self.pullBranch = pullBranch
        self.runGitAction = runGitAction
        self.confirmGitAction = confirmGitAction
        self.mergeBack = mergeBack
        self.copyThread = copyThread
        self.openSideChat = openSideChat
        self.backToMainThread = backToMainThread
        self.archiveSideChat = archiveSideChat
        self.openComputerUseHistory = openComputerUseHistory
        self.followThread = followThread
        self.stopFollowing = stopFollowing
    }

    /// No destination wired yet.
    public static var none: ThreadChromeDestinations { ThreadChromeDestinations() }

    /// The destinations that are wired.
    public var available: Set<ThreadChromeActionKind> {
        let wired: [(ThreadChromeActionKind, Bool)] = [
            (.openReview, openReview != nil),
            (.openGitOverview, openGitOverview != nil),
            (.openFiles, openFiles != nil),
            (.openTerminal, openTerminal != nil),
            (.openNewTerminal, openNewTerminal != nil),
            (.closeTerminals, closeTerminals != nil),
            (.runProjectScript, runProjectScript != nil),
            (.openChangeRequest, openChangeRequest != nil),
            (.pullBranch, pullBranch != nil),
            (.runGitAction, runGitAction != nil),
            (.confirmGitAction, confirmGitAction != nil),
            (.mergeBack, mergeBack != nil),
            (.copyThread, copyThread != nil),
            (.openSideChat, openSideChat != nil),
            (.backToMainThread, backToMainThread != nil),
            (.archiveSideChat, archiveSideChat != nil),
            (.openComputerUseHistory, openComputerUseHistory != nil),
            (.followThread, followThread != nil),
            (.stopFollowing, stopFollowing != nil),
        ]
        return Set(wired.filter(\.1).map(\.0))
    }

    /// Runs a navigation action. Returns false when the destination is not wired.
    @discardableResult
    public func perform(_ action: ThreadChromeAction) -> Bool {
        func run(_ closure: (() -> Void)?) -> Bool {
            guard let closure else { return false }
            closure()
            return true
        }
        switch action {
        case .openReview: return run(openReview)
        case .mergeBack: return run(mergeBack)
        case .openGitOverview: return run(openGitOverview)
        case .openFiles: return run(openFiles)
        case .openTerminal(let id): return run(openTerminal.map { open in { open(id) } })
        case .openNewTerminal: return run(openNewTerminal)
        case .closeTerminals(let ids): return run(closeTerminals.map { close in { close(ids) } })
        case .runProjectScript(let id): return run(runProjectScript.map { start in { start(id) } })
        case .copyThread: return run(copyThread)
        case .openSideChat: return run(openSideChat)
        case .backToMainThread: return run(backToMainThread)
        case .archiveSideChat: return run(archiveSideChat)
        case .openComputerUseHistory: return run(openComputerUseHistory)
        case .followThread: return run(followThread)
        case .stopFollowing: return run(stopFollowing)
        case .none, .gitQuickAction, .openBoard, .findInThread: return false
        }
    }

    /// Runs the Git quick action's intent. Returns false when its destination is not wired.
    @discardableResult
    public func perform(_ intent: ThreadGitQuickIntent) -> Bool {
        switch intent {
        case .none:
            return false
        case .openChangeRequest(let url):
            guard let openChangeRequest else { return false }
            openChangeRequest(url)
        case .pull:
            guard let pullBranch else { return false }
            pullBranch()
        case .run(let action):
            guard let runGitAction else { return false }
            runGitAction(action)
        case .confirm(let action):
            guard let confirmGitAction else { return false }
            confirmGitAction(action)
        }
        return true
    }
}
