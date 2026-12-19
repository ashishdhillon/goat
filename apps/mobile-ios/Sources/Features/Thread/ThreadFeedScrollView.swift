import SwiftUI

/// Everything between the thread header and the composer: the RN feed rows (messages, turn folds, work-log
/// headers and rows, subagents, the thinking row) in one bottom-anchored scroll view.
///
/// Navigation the feed starts goes through the caller's closures when given, otherwise through the app's
/// `GoatNavigator` when it can open the destination (RN routes `Thread` and `ThreadReview`). A control whose
/// destination cannot open is drawn without its tap, never as a button that does nothing.
public struct ThreadFeedScrollView: View {
    @Environment(\.goatPalette) private var palette
    @Environment(GoatNavigator.self) private var navigator: GoatNavigator?
    @Bindable public var viewModel: ThreadDetailViewModel
    public let detail: ThreadDetailSnapshot
    @Binding public var scrolledRowID: String?
    public let onOpenThread: ((String) -> Void)?
    public let onOpenTurnDiff: ((ThreadFeedCheckpoint) -> Void)?
    @State private var disclosureSettling = false
    @State private var settleTask: Task<Void, Never>?

    public init(
        viewModel: ThreadDetailViewModel,
        detail: ThreadDetailSnapshot,
        scrolledRowID: Binding<String?>,
        onOpenThread: ((String) -> Void)? = nil,
        onOpenTurnDiff: ((ThreadFeedCheckpoint) -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.detail = detail
        self._scrolledRowID = scrolledRowID
        self.onOpenThread = onOpenThread
        self.onOpenTurnDiff = onOpenTurnDiff
    }

    private var feedState: ThreadFeedState { viewModel.feedState }

    private var openThread: ((String) -> Void)? {
        ThreadFeedNavigation.openThread(caller: onOpenThread, navigator: navigator, environmentID: viewModel.machineID ?? "")
    }

    private var openTurnDiff: ((ThreadFeedCheckpoint) -> Void)? {
        ThreadFeedNavigation.openTurnDiff(
            caller: onOpenTurnDiff, navigator: navigator,
            thread: GoatThreadRef(environmentId: viewModel.machineID ?? "", threadId: viewModel.threadID)
        )
    }

    public var body: some View {
        let openThread = openThread
        let openTurnDiff = openTurnDiff
        let resolved = ThreadFeedSourceResolver.resolve(
            feed: detail.feed,
            messages: detail.messages,
            isStreamingActive: detail.isStreamingActive
        )
        let rows = feedState.rows(for: resolved)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in
                    ThreadFeedRowView(
                        row: row,
                        viewModel: viewModel,
                        disclose: disclose,
                        onOpenThread: openThread,
                        onOpenTurnDiff: openTurnDiff
                    )
                    .id(row.id)
                }
            }
            .scrollTargetLayout()
            .padding(GoatTokens.Layout.screenHorizontalPadding)
        }
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .alignment)
        // Opening or closing a row keeps the toggled row in place (`useThreadFeedDisclosureMotion.ts:96-141`);
        // otherwise a growing reply stays pinned to the bottom.
        .defaultScrollAnchor(disclosureSettling ? .top : .bottom, for: .sizeChanges)
        .scrollPosition(id: $scrolledRowID, anchor: .bottom)
        // RN's feed never dismisses the keyboard on scroll (`keyboardDismissMode="none"`, `ThreadFeed.tsx:844-845`, U3-32).
        .scrollDismissesKeyboard(.never)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            let bottomOffset = geometry.contentOffset.y + geometry.containerSize.height
            return bottomOffset >= max(0, geometry.contentSize.height - 48)
        } action: { _, isNearBottom in
            viewModel.updateScrollPinnedToBottom(isNearBottom)
        }
        .onScrollPhaseChange { _, phase in
            viewModel.updateScrollDragging(phase == .interacting)
        }
        .onChange(of: detail.messages.last?.id) { _, lastID in
            if viewModel.scrollState.isPinnedToBottom, let lastID { scrolledRowID = lastID }
        }
        .onChange(of: resolved.source.latestRun, initial: true) { _, latest in
            feedState.observeLatestRun(latest)
        }
    }

    /// Holds the toggled row in place while the opened or closed rows lay out (RN pauses end-following for
    /// the disclosure, `thread-feed/useThreadFeedDisclosureMotion.ts:96-141`).
    private func disclose(_ change: () -> Void) {
        disclosureSettling = true
        change()
        settleTask?.cancel()
        settleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(360))
            guard !Task.isCancelled else { return }
            disclosureSettling = false
        }
    }
}


/// Where the feed's links go. Each returns nil when neither the caller nor the app's navigator can open the
/// destination, and the control is then drawn without a tap.
enum ThreadFeedNavigation {
    /// A child agent's row opens its thread (RN `thread-work-log.tsx:1297-1309`, `thread-subagent-group.tsx:94-235`).
    @MainActor
    static func openThread(caller: ((String) -> Void)?, navigator: GoatNavigator?, environmentID: String) -> ((String) -> Void)? {
        if let caller { return caller }
        guard let navigator, navigator.canOpen(.thread) else { return nil }
        return { threadID in
            _ = navigator.navigate(.thread(.existing(GoatThreadRef(environmentId: environmentID, threadId: threadID))))
        }
    }

    /// The diff stat pushes the thread's review (RN `TurnDiffStat.tsx:17-20`, `ThreadFeed.tsx:159-168`, U3-23).
    @MainActor
    static func openTurnDiff(
        caller: ((ThreadFeedCheckpoint) -> Void)?, navigator: GoatNavigator?, thread: GoatThreadRef
    ) -> ((ThreadFeedCheckpoint) -> Void)? {
        if let caller { return caller }
        guard let navigator, navigator.canOpen(.threadReview) else { return nil }
        return { _ in _ = navigator.navigate(.threadReview(thread)) }
    }
}

/// One feed row (RN `renderFeedEntry`, `features/threads/thread-feed/renderFeedEntry.tsx:34-345`).
public struct ThreadFeedRowView: View {
    public let row: ThreadFeedRow
    @Bindable public var viewModel: ThreadDetailViewModel
    public let disclose: (() -> Void) -> Void
    public let onOpenThread: ((String) -> Void)?
    public let onOpenTurnDiff: ((ThreadFeedCheckpoint) -> Void)?

    public init(
        row: ThreadFeedRow,
        viewModel: ThreadDetailViewModel,
        disclose: @escaping (() -> Void) -> Void,
        onOpenThread: ((String) -> Void)?,
        onOpenTurnDiff: ((ThreadFeedCheckpoint) -> Void)?
    ) {
        self.row = row
        self.viewModel = viewModel
        self.disclose = disclose
        self.onOpenThread = onOpenThread
        self.onOpenTurnDiff = onOpenTurnDiff
    }

    private var feedState: ThreadFeedState { viewModel.feedState }

    public var body: some View {
        switch row {
        case .message(let model):
            messageRow(model)
        case .runFold(let model):
            ThreadRunFoldRowView(
                model: model,
                onToggle: { disclose { feedState.toggleRunFold(model.runID) } },
                onOpenTurnDiff: onOpenTurnDiff
            )
        case .workToggle(let model):
            ThreadWorkToggleRowView(
                model: model,
                onToggle: { disclose { feedState.toggleWorkGroup(model.groupID) } },
                onOpenTurnDiff: onOpenTurnDiff
            )
            .padding(.bottom, model.continuesWorkLog ? 0 : ThreadWorkLogMetrics.blockBottomMargin)
        case .workLog(let model):
            workLog(model)
                .padding(.bottom, model.continuesWorkLog ? 0 : ThreadWorkLogMetrics.blockBottomMargin)
        case .subagents(let model):
            ThreadSubagentGroupView(
                model: model,
                isExpanded: feedState.isRowExpanded(model.id),
                onToggle: { disclose { feedState.toggleWorkRow(model.id, standInGroupID: nil) } },
                onOpenThread: onOpenThread
            )
        case .thinking(_, let label):
            ThreadThinkingRowView(label: label)
        case .item(let item):
            ThreadFeedRetainedItemView(item: item)
        }
    }

    @ViewBuilder
    private func workLog(_ model: ThreadWorkLogRowsModel) -> some View {
        if model.isGroupDetail {
            ThreadWorkGroupDetailList(
                groupID: model.id,
                savedOffset: Binding(
                    get: { feedState.groupScrollOffsets[model.id] ?? 0 },
                    set: { feedState.groupScrollOffsets[model.id] = $0 }
                )
            ) {
                ForEach(model.rows) { activityRow($0) }
            }
        } else {
            VStack(alignment: .leading, spacing: ThreadWorkLogMetrics.rowGap) {
                ForEach(model.rows) { activityRow($0) }
            }
        }
    }

    private func activityRow(_ row: ThreadWorkActivityRow) -> some View {
        ThreadWorkActivityRowView(
            row: row,
            isExpanded: feedState.isRowExpanded(row.id),
            isCopied: feedState.copiedRowID == row.id,
            onToggle: { disclose { feedState.toggleWorkRow(row.id, standInGroupID: row.standInGroupID) } },
            onCopied: { feedState.markCopied(row.id) },
            onOpenThread: onOpenThread
        )
    }

    @ViewBuilder
    private func messageRow(_ model: ThreadFeedMessageRow) -> some View {
        let message = model.message.item
        let askDecisionID = message.askRequest?.decisionID ?? message.id
        VStack(alignment: .leading, spacing: 0) {
            ThreadMessageCardView(
                message: message,
                streamingTail: message.isStreaming ? viewModel.streamingTail : nil,
                askDraftText: Binding(
                    get: { viewModel.inlineAskDrafts[askDecisionID] ?? "" },
                    set: { viewModel.inlineAskDrafts[askDecisionID] = $0 }
                ),
                showsAssistantMeta: model.showsAssistantMeta,
                canReadResponse: model.canReadResponse,
                onResolveApproval: { decisionID, action in
                    Task { await viewModel.resolveInlineApproval(decisionID: decisionID, action: action) }
                },
                onAnswerAsk: { decisionID, answer in
                    Task { await viewModel.answerInlineAsk(decisionID: decisionID, answer: answer) }
                }
            )
            if model.showsAssistantMeta, let checkpoint = model.checkpoint {
                ThreadTurnDiffStatView(checkpoint: checkpoint, onOpen: onOpenTurnDiff)
            }
        }
        .padding(.top, message.role == .user ? 8 : 0)
        .padding(.bottom, message.role == .user || model.showsAssistantMeta ? 20 : 4)
    }

}

