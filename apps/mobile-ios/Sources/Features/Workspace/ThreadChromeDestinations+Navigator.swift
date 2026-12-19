import Foundation

extension ThreadChromeDestinations {
    /// The thread chrome's destinations through the shell navigator. Each one exists only while its route has a
    /// registered screen, so a control appears the moment its lane registers the route (no dead buttons).
    ///
    /// Not routed here: actions that run on the host (git run, pull, merge back, copy thread, side chat, follow,
    /// computer-use history) and the Board, which wait on their client calls and lanes; `GitConfirm` carries no
    /// `confirmAction` param yet (RN `ThreadGitControls.tsx:279-283`); opening a PR by URL needs the PR lane's
    /// URL parser (RN `useOpenPullRequest`); Search history needs the `HistorySearchSheet` route.
    @MainActor
    static func routed(through navigator: GoatNavigator, thread ref: GoatThreadRef) -> ThreadChromeDestinations {
        func when(_ name: GoatRouteName, _ open: @escaping () -> Void) -> (() -> Void)? {
            navigator.canOpen(name) ? open : nil
        }
        let terminalOpen = navigator.canOpen(.threadTerminal)
        let draft = GoatRoute.thread(.draft(GoatThreadDraft()))
        return ThreadChromeDestinations(
            openReview: when(.threadReview) { navigator.navigate(.threadReview(ref)) },
            openGitOverview: when(.gitOverview) { navigator.navigate(.gitOverview(ref)) },
            openFiles: when(.threadFiles) { navigator.navigate(.threadFiles(ref)) },
            openTerminal: terminalOpen ? { terminalID in
                navigator.navigate(.threadTerminal(ref, terminal: terminalID.map { .existing(terminalId: $0) } ?? .new))
            } : nil,
            openNewTerminal: when(.threadTerminal) { navigator.navigate(.threadTerminal(ref, terminal: .new)) },
            runProjectScript: terminalOpen ? { scriptID in
                navigator.navigate(.threadTerminal(ref, terminal: .projectScript(scriptId: scriptID)))
            } : nil,
            startNewTask: navigator.registry.canDraw(draft)
                ? { navigator.selectDetail(.thread(.draft(GoatThreadDraft()))) }
                : nil
        )
    }
}
