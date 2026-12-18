import Foundation
import Observation

/// Thread chrome state: the host's header snapshot plus the Find bar and Board sheet, which the thread screen
/// presents itself (11C views). Every other control goes to `ThreadChromeDestinations`.
@Observable
@MainActor
public final class ThreadChromeViewModel {
    public let threadID: String
    private let client: any GoatCoreClientProtocol
    private let boardService: (any ThreadBoardServiceProtocol)?

    /// RN's loading state until the host answers; kept when the load fails, as RN keeps a null git status.
    public private(set) var snapshot: ThreadChromeSnapshot
    public private(set) var lastLoadError: String?
    /// Non-nil while the Find bar is open.
    public private(set) var findViewModel: ConversationFindViewModel?
    /// Non-nil while the Board sheet is up.
    public var boardViewModel: ThreadBoardViewModel?
    /// An alert RN shows from the Git quick action.
    public var alert: ThreadChromeAlert?

    public init(
        threadID: String,
        client: any GoatCoreClientProtocol,
        boardService: (any ThreadBoardServiceProtocol)? = nil
    ) {
        self.threadID = threadID
        self.client = client
        self.boardService = boardService
        self.snapshot = .unloaded(threadID: threadID)
    }

    public func load() async {
        do {
            snapshot = try await client.loadThreadChrome(threadID: threadID)
            lastLoadError = nil
        } catch {
            lastLoadError = error.localizedDescription
        }
    }

    /// Destinations wired by the shell plus the two this screen runs itself.
    public func available(with destinations: ThreadChromeDestinations) -> Set<ThreadChromeActionKind> {
        var kinds = destinations.available
        kinds.insert(.findInThread)
        if boardService != nil { kinds.insert(.openBoard) }
        return kinds
    }

    /// Runs a menu or bar action. `messages` feeds Find.
    public func perform(
        _ action: ThreadChromeAction,
        destinations: ThreadChromeDestinations,
        messages: [ThreadMessageItem]
    ) {
        switch action {
        case .findInThread:
            openFind(messages: messages)
        case .openBoard:
            guard let boardService, snapshot.board != nil else { return }
            boardViewModel = ThreadBoardViewModel(threadID: threadID, service: boardService)
        case .gitQuickAction:
            alert = destinations.perform(
                ThreadGitMenuLogic.quickIntent(for: snapshot),
                terms: snapshot.gitStatus?.terminology ?? .pullRequest
            )
        default:
            destinations.perform(action)
        }
    }

    /// Opens Find, or focuses the open bar again (RN `ConversationFindBar.tsx:120-123`).
    public func openFind(messages: [ThreadMessageItem]) {
        if let findViewModel {
            findViewModel.open()
            return
        }
        findViewModel = ConversationFindViewModel(messages: messages)
    }

    public func closeFind() {
        findViewModel = nil
    }

    /// Keeps Find's entries in step with the conversation while the bar is open.
    public func updateFindEntries(_ messages: [ThreadMessageItem]) {
        findViewModel?.updateEntries(messages.filter { !$0.body.isEmpty }.map(ConversationFindEntry.init(message:)))
    }

    public func closeBoard() {
        boardViewModel = nil
    }
}
