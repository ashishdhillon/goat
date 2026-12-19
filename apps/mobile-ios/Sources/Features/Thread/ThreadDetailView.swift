import SwiftUI

/// 120Hz bottom-anchored Thread Detail surface using `ScrollView` + `LazyVStack` +
/// `.defaultScrollAnchor(.bottom)` + `.scrollPosition(id:anchor:.bottom)` +
/// `.onScrollGeometryChange` + `.onScrollPhaseChange` (zero `List`, zero `scaleY: -1`).
public struct ThreadDetailView: View {
    @Environment(\.goatPalette) private var palette
    @Environment(\.threadHeaderLayout) private var headerLayoutOverride
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @Bindable public var viewModel: ThreadDetailViewModel
    @State private var chrome: ThreadChromeViewModel
    @State private var scrolledMessageID: String?
    @State private var windowMetrics: ThreadWindowMetrics?
    private let destinations: ThreadChromeDestinations

    /// `destinations` come from the shell's navigator; a destination left nil hides its control.
    /// `boardService` makes the thread's Board reachable from Thread actions.
    public init(
        viewModel: ThreadDetailViewModel,
        destinations: ThreadChromeDestinations = .none,
        boardService: (any ThreadBoardServiceProtocol)? = nil
    ) {
        self.viewModel = viewModel
        self.destinations = destinations
        _chrome = State(initialValue: ThreadChromeViewModel(
            threadID: viewModel.threadID,
            client: viewModel.client,
            boardService: boardService
        ))
    }

    public var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottomTrailing) {
                feedBody

                if !viewModel.scrollState.isPinnedToBottom && !viewModel.messages.isEmpty {
                    JumpToBottomPill(unreadCount: viewModel.scrollState.unreadWhileDetachedCount) {
                        scrolledMessageID = viewModel.messages.last?.id
                        viewModel.markJumpedToBottom()
                    }
                    .padding(.trailing, GoatTokens.Layout.screenHorizontalPadding)
                    .padding(.bottom, 12)
                }
            }
            .overlay(alignment: .top) {
                findBar
            }

            Divider().overlay(palette.border.color)

            ThreadComposerBarView(viewModel: viewModel) {
                scrolledMessageID = viewModel.messages.last?.id
                viewModel.markJumpedToBottom()
            }
        }
        .background(ThreadRNFeedStyle.threadCanvas(for: palette).color.ignoresSafeArea())
        .navigationTitle(navigationTitle)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .modifier(ThreadNavigationSubtitle(subtitle: navigationSubtitle))
        .toolbar { headerToolbar }
        #if os(iOS)
        .navigationBarBackButtonHidden(headerLayout.usesSplitView)
        .background { ThreadWindowMetricsReader(metrics: $windowMetrics) }
        #endif
        .alert(
            chrome.alert?.title ?? "",
            isPresented: Binding(get: { chrome.alert != nil }, set: { if !$0 { chrome.alert = nil } }),
            presenting: chrome.alert
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { alert in
            Text(alert.message)
        }
        .sheet(isPresented: $viewModel.isModelPickerPresented) {
            ComposerModelPickerSheet(
                models: viewModel.availableModels,
                currentConfig: viewModel.composerConfig
            ) { updated in
                Task { await viewModel.updateComposerConfiguration(updated) }
            }
            .environment(\.goatPalette, palette)
        }
        .sheet(isPresented: boardPresented) {
            if let board = chrome.boardViewModel {
                ThreadBoardSheet(viewModel: board, window: windowMetrics) { chrome.closeBoard() }
                    .environment(\.goatPalette, palette)
            }
        }
        .onChange(of: viewModel.messages) { _, messages in
            chrome.updateFindEntries(messages)
        }
        .task(id: viewModel.loadTaskKey) {
            await viewModel.load()
            scrolledMessageID = viewModel.messages.last?.id
            viewModel.markJumpedToBottom()
        }
        .task(id: viewModel.threadID) {
            await chrome.load()
        }
    }

    private var boardPresented: Binding<Bool> {
        Binding(
            get: { chrome.boardViewModel != nil },
            set: { presented in if !presented { chrome.closeBoard() } }
        )
    }

    private var navigationTitle: String {
        if case .loaded(let detail) = viewModel.loadState {
            return ThreadHeaderLogic.title(snapshot: chrome.snapshot, threadTitle: detail.summary.title)
        }
        return "Thread"
    }

    private var navigationSubtitle: String? {
        guard case .loaded(let detail) = viewModel.loadState else { return nil }
        return ThreadHeaderLogic.subtitle(
            snapshot: chrome.snapshot,
            projectName: detail.summary.projectName,
            machineName: detail.summary.machineName
        )
    }

    private var headerLayout: ThreadHeaderLayout {
        if let headerLayoutOverride { return headerLayoutOverride }
        #if os(iOS)
        return ThreadHeaderLayout.derive(
            isPad: UIDevice.current.userInterfaceIdiom == .pad,
            horizontalRegular: horizontalSizeClass == .regular,
            window: windowMetrics
        )
        #else
        return .phone
        #endif
    }

    @ToolbarContentBuilder
    private var headerToolbar: some ToolbarContent {
        let available = chrome.available(with: destinations)
        let snapshot = chrome.snapshot
        let layout = headerLayout
        ThreadHeaderToolbar(
            items: ThreadHeaderLogic.items(snapshot: snapshot, layout: layout, available: available),
            gitEntries: ThreadGitMenuLogic.menuEntries(snapshot: snapshot, available: available),
            terminalEntries: ThreadHeaderLogic.terminalMenuEntries(snapshot: snapshot, available: available),
            threadActionEntries: ThreadHeaderLogic.threadActionEntries(snapshot: snapshot, layout: layout, available: available),
            tint: palette.foreground.color,
            showsNewTask: ThreadHeaderLogic.showsNewTask(snapshot: snapshot, layout: layout, available: available),
            onAction: { action in
                chrome.perform(action, destinations: destinations, messages: viewModel.messages)
            }
        )
    }

    /// RN mounts the find bar over the top of the conversation (`ThreadDetailScreen.tsx:1543-1557`).
    @ViewBuilder
    private var findBar: some View {
        if let find = chrome.findViewModel {
            let available = chrome.available(with: destinations)
            ConversationFindBarView(
                viewModel: find,
                placeholder: "Find in thread",
                onReveal: { match in scrolledMessageID = match.entryId },
                onSearchHistory: ThreadHeaderLogic.showsSearchHistory(snapshot: chrome.snapshot, available: available)
                    ? destinations.openHistorySearch
                    : nil,
                onClose: { chrome.closeFind() }
            )
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
    }

    @ViewBuilder
    private var feedBody: some View {
        switch viewModel.loadState {
        case .idle, .loading:
            GoatLoadingSkeletonView(label: "Loading conversation", rowCount: 3)
        case .failed(let message):
            GoatErrorStateView(
                title: "Could not load thread",
                message: message,
                onRetry: { Task { await viewModel.load() } }
            )
        case .loaded(let detail):
            if detail.messages.isEmpty {
                GoatEmptyStateView(
                    symbolName: "bubble.left.and.bubble.right",
                    title: "Start the conversation",
                    subtitle: "Type a message, @mention an agent, or run a /slash command below."
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(detail.messages) { message in
                            let askDecisionID = message.askRequest?.decisionID ?? message.id
                            ThreadMessageCardView(
                                message: message,
                                streamingTail: message.isStreaming ? viewModel.streamingTail : nil,
                                askDraftText: Binding(
                                    get: { viewModel.inlineAskDrafts[askDecisionID] ?? "" },
                                    set: { viewModel.inlineAskDrafts[askDecisionID] = $0 }
                                ),
                                onResolveApproval: { decisionID, action in
                                    Task { await viewModel.resolveInlineApproval(decisionID: decisionID, action: action) }
                                },
                                onAnswerAsk: { decisionID, answer in
                                    Task { await viewModel.answerInlineAsk(decisionID: decisionID, answer: answer) }
                                }
                            )
                            .id(message.id)
                        }
                    }
                    .scrollTargetLayout()
                    .padding(GoatTokens.Layout.screenHorizontalPadding)
                }
                .defaultScrollAnchor(.bottom)
                .scrollPosition(id: $scrolledMessageID, anchor: .bottom)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    let bottomOffset = geometry.contentOffset.y + geometry.containerSize.height
                    let threshold = max(0, geometry.contentSize.height - 48)
                    return bottomOffset >= threshold
                } action: { _, isNearBottom in
                    viewModel.updateScrollPinnedToBottom(isNearBottom)
                }
                .onScrollPhaseChange { _, newPhase in
                    viewModel.updateScrollDragging(newPhase == .interacting)
                }
                .onChange(of: detail.messages.last?.id) { _, newLastID in
                    if viewModel.scrollState.isPinnedToBottom, let newLastID {
                        scrolledMessageID = newLastID
                    }
                }
            }
        }
    }
}

/// iOS 26 shows the RN glass header's subtitle line (`useThreadHeaderOptions.tsx:140`); earlier systems show none, as RN does.
private struct ThreadNavigationSubtitle: ViewModifier {
    let subtitle: String?

    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *), let subtitle {
            content.navigationSubtitle(subtitle)
        } else {
            content
        }
        #else
        content
        #endif
    }
}
