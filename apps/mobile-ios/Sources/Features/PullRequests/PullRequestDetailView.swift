import SwiftUI

/// Pushed Pull Request detail screen (`GoatRoute.pullRequest`).
/// Never wraps its own `NavigationStack` and never shows inline Approve / Request Changes buttons.
public struct PullRequestDetailView: View {
    @Environment(\.goatPalette) private var palette
    @Environment(\.openURL) private var openURL
    @Environment(GoatNavigator.self) private var navigator: GoatNavigator?

    @State private var viewModel: PullRequestDetailViewModel

    public init(
        target: GoatPullRequestTarget,
        coordinator: PullRequestCoordinatorStore,
        viewModel: PullRequestDetailViewModel? = nil
    ) {
        self._viewModel = State(
            initialValue: viewModel ?? PullRequestDetailViewModel(target: target, coordinator: coordinator)
        )
    }

    private var subtitleText: String {
        viewModel.isConnected ? viewModel.target.repository : "\(viewModel.target.repository) · Offline"
    }

    public var body: some View {
        VStack(spacing: 0) {
            fallbackSubtitleHeader
            if let feedback = viewModel.feedbackMessage {
                feedbackBanner(feedback, isError: viewModel.feedbackIsError)
            }
            tabSelector
            tabBody
        }
        .background(palette.screen.color.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            floatingBottomToolbar
        }
        .navigationTitle("#\(viewModel.target.number)")
        .modifier(PullRequestNavigationSubtitleModifier(subtitle: subtitleText))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: trailingPlacement) {
                overflowMenu
            }
        }
        .confirmationDialog(
            viewModel.pendingConfirmation?.title ?? "",
            isPresented: Binding(
                get: { viewModel.pendingConfirmation != nil },
                set: { if !$0 { viewModel.pendingConfirmation = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let confirmation = viewModel.pendingConfirmation {
                Button(
                    confirmation.confirmTitle,
                    role: confirmation.isDestructive ? .destructive : nil
                ) {
                    Task { await viewModel.confirmPendingAction() }
                }
                Button("Cancel", role: .cancel) {
                    viewModel.pendingConfirmation = nil
                }
            }
        } message: {
            if let confirmation = viewModel.pendingConfirmation {
                Text(confirmation.message)
            }
        }
        .task(id: viewModel.target.storageKey) {
            if viewModel.detail == nil {
                await viewModel.loadAll()
            }
        }
        .task(id: viewModel.coordinator.refreshNonce(for: viewModel.target)) {
            let nonce = viewModel.coordinator.refreshNonce(for: viewModel.target)
            if nonce > 0 {
                await viewModel.loadAll()
            }
        }
    }

    private var trailingPlacement: ToolbarItemPlacement {
        #if os(iOS)
        return .topBarTrailing
        #else
        return .primaryAction
        #endif
    }

    // MARK: - Header & Tabs

    @ViewBuilder
    private var fallbackSubtitleHeader: some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            EmptyView()
        } else {
            HStack {
                Text(subtitleText)
                    .font(GoatTokens.Typography.caption)
                    .foregroundStyle(palette.foregroundMuted.color)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, GoatTokens.Layout.screenHorizontalPadding)
            .padding(.top, 4)
            .padding(.bottom, 2)
        }
    }

    private var tabSelector: some View {
        Picker(
            "Pull request section",
            selection: Binding(
                get: { viewModel.selectedTab },
                set: { viewModel.selectedTab = $0 }
            )
        ) {
            ForEach(viewModel.availableTabs) { tab in
                Text(tab.title).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, GoatTokens.Layout.screenHorizontalPadding)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var tabBody: some View {
        if viewModel.isLoading && viewModel.detail == nil {
            GoatLoadingSkeletonView(label: "Loading pull request…", rowCount: 4)
        } else if let errorMessage = viewModel.loadErrorMessage, viewModel.detail == nil {
            GoatErrorStateView(
                title: "Couldn't load pull request",
                message: errorMessage,
                onRetry: { Task { await viewModel.loadAll() } }
            )
        } else {
            switch viewModel.selectedTab {
            case .overview:
                ScrollView {
                    PullRequestOverviewContentView(viewModel: viewModel)
                        .padding(.horizontal, GoatTokens.Layout.screenHorizontalPadding)
                        .padding(.top, 6)
                        .padding(.bottom, 24)
                }
                .refreshable { await viewModel.refresh() }
            case .guide:
                ScrollView {
                    PullRequestGuideTabContentView(
                        target: viewModel.target,
                        coordinator: viewModel.coordinator,
                        envelope: viewModel.guideEnvelope,
                        isBusy: viewModel.isGuideBusy,
                        errorMessage: viewModel.guideErrorMessage,
                        onRefresh: { await viewModel.loadGuide() },
                        onGenerate: { await viewModel.generateGuide() }
                    )
                    .padding(.horizontal, GoatTokens.Layout.screenHorizontalPadding)
                    .padding(.top, 6)
                    .padding(.bottom, 24)
                }
                .refreshable { await viewModel.refresh() }
            case .activity:
                ScrollView {
                    PullRequestActivityContentView(viewModel: viewModel)
                        .padding(.horizontal, GoatTokens.Layout.screenHorizontalPadding)
                        .padding(.top, 6)
                        .padding(.bottom, 24)
                }
                .refreshable { await viewModel.refresh() }
            }
        }
    }

    private func feedbackBanner(_ message: String, isError: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isError ? palette.danger.color : palette.statusOnline.color)
            Text(message)
                .font(GoatTokens.Typography.caption)
                .foregroundStyle(palette.foreground.color)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button {
                viewModel.clearFeedback()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.iconMuted.color)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss message")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.card.color)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isError ? palette.danger.color.opacity(0.45) : palette.border.color,
                    lineWidth: GoatTokens.Layout.borderWidth
                )
        )
        .padding(.horizontal, GoatTokens.Layout.screenHorizontalPadding)
        .padding(.top, 4)
    }

    // MARK: - Overflow Menu (Exact RN 10-item order & gating)

    private var overflowMenu: some View {
        let detail = viewModel.detail
        let entry = detail?.entry
        let capabilities = detail?.capabilities
        let providerName = entry?.providerName ?? "provider"
        let prURLString = entry?.url ?? viewModel.target.navigationUrl ?? ""
        let prURL = URL(string: prURLString)
        let isOpen = entry?.state == .open || entry?.state == .draft
        let isMerged = entry?.state == .merged

        return Menu {
            // 1. Submit review
            Button {
                navigator?.navigate(.pullRequestReview(.init(target: viewModel.target, mode: .review)))
            } label: {
                Label("Submit review", systemImage: "text.bubble")
            }

            // 2. Add comment
            Button {
                navigator?.navigate(.pullRequestReview(.init(target: viewModel.target, mode: .comment)))
            } label: {
                Label("Add comment", systemImage: "plus.bubble")
            }

            // 3. Edit title
            Button {
                navigator?.navigate(.pullRequestEdit(.init(target: viewModel.target, field: .title)))
            } label: {
                Label("Edit title", systemImage: "pencil")
            }

            // 4. Edit description
            Button {
                navigator?.navigate(.pullRequestEdit(.init(target: viewModel.target, field: .body)))
            } label: {
                Label("Edit description", systemImage: "doc.text")
            }

            // 5. Allow edits from maintainers
            if let detail, detail.capabilities.canEditMaintainerEdits {
                Button {
                    Task { await viewModel.toggleMaintainerEdits() }
                } label: {
                    Label(
                        "Allow edits from maintainers",
                        systemImage: detail.maintainerCanModify ? "checkmark" : "circle"
                    )
                }
                .disabled(!viewModel.canWrite || viewModel.isPerformingAction)
            }

            Divider()

            // 6. Open on <provider>
            if let prURL {
                Button {
                    openURL(prURL)
                } label: {
                    Label("Open on \(providerName)", systemImage: "arrow.up.right")
                }
            }

            // 7. Copy link
            if !prURLString.isEmpty {
                Button {
                    PullRequestClipboardHelper.copy(prURLString)
                    viewModel.showFeedback("Link copied.", isError: false)
                } label: {
                    Label("Copy link", systemImage: "link")
                }
            }

            // 8. Share…
            if let prURL {
                ShareLink(item: prURL) {
                    Label("Share…", systemImage: "square.and.arrow.up")
                }
            }

            // 9. Close / Reopen pull request
            if entry != nil, !isMerged {
                Divider()
                Button(role: isOpen ? .destructive : nil) {
                    viewModel.requestConfirmation(for: isOpen ? .close : .reopen)
                } label: {
                    Label(
                        isOpen ? "Close pull request" : "Reopen pull request",
                        systemImage: isOpen ? "xmark.circle" : "arrow.uturn.left.circle"
                    )
                }
                .disabled(!viewModel.canWrite || viewModel.isPerformingAction)
            }

            // 10. Delete branch
            if let entry, capabilities?.deleteBranch == true, entry.state != .open {
                Button(role: .destructive) {
                    viewModel.requestConfirmation(for: .deleteBranch)
                } label: {
                    Label("Delete branch", systemImage: "trash")
                }
                .disabled(!viewModel.canWrite || viewModel.isPerformingAction)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(palette.icon.color)
                .frame(minWidth: 36, minHeight: 36)
        }
        .accessibilityLabel("Pull request actions")
    }

    // MARK: - Bottom Floating Toolbar

    private var floatingBottomToolbar: some View {
        HStack(spacing: 10) {
            if viewModel.isConnected && viewModel.canWrite {
                aiHelpersMenu
            }

            primaryToolbarButton
                .frame(maxWidth: .infinity)

            Button {
                navigator?.navigate(.pullRequestFiles(.init(target: viewModel.target)))
            } label: {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(palette.icon.color)
                    .frame(
                        minWidth: GoatTokens.Layout.minTouchTarget,
                        minHeight: GoatTokens.Layout.minTouchTarget
                    )
                    .background(palette.groupedCard.color)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Changed files")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .reviewFloatingGlass(cornerRadius: GoatTokens.Radius.floatingDock)
        .padding(.horizontal, GoatTokens.Layout.screenHorizontalPadding)
        .padding(.bottom, 8)
    }

    private var aiHelpersMenu: some View {
        Menu {
            Button {
                launchPullRequestThread(prompt: "Explain pull request #\(viewModel.target.number) in \(viewModel.target.repository).")
            } label: {
                Label("Explain this PR", systemImage: "doc.text.magnifyingglass")
            }
            Button {
                launchPullRequestThread(prompt: "Address review feedback on pull request #\(viewModel.target.number) in \(viewModel.target.repository).")
            } label: {
                Label("Address feedback", systemImage: "text.bubble")
            }
            Button {
                launchPullRequestThread(prompt: "Resolve merge conflicts on pull request #\(viewModel.target.number) in \(viewModel.target.repository).")
            } label: {
                Label("Resolve conflicts", systemImage: "arrow.triangle.merge")
            }
            Button {
                launchPullRequestThread(prompt: "Watch pull request #\(viewModel.target.number) in \(viewModel.target.repository) for CI and review updates.")
            } label: {
                Label("Watch PR", systemImage: "bell")
            }
        } label: {
            Image(systemName: "wrench")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(palette.icon.color)
                .frame(
                    minWidth: GoatTokens.Layout.minTouchTarget,
                    minHeight: GoatTokens.Layout.minTouchTarget
                )
                .background(palette.groupedCard.color)
                .clipShape(Circle())
        }
        .accessibilityLabel("Pull request helpers")
    }

    @ViewBuilder
    private var primaryToolbarButton: some View {
        let pendingCount = viewModel.pendingReviewCommentCount
        if pendingCount > 0 {
            GoatPrimaryButton(
                "Submit review · \(pendingCount)",
                systemImage: "text.bubble",
                isFullWidth: true
            ) {
                navigator?.navigate(.pullRequestReview(.init(target: viewModel.target, mode: .review)))
            }
        } else if let linked = viewModel.linkedThreads.first {
            GoatPrimaryButton(
                "Continue thread",
                systemImage: "bubble.left.and.text.bubble.right",
                isFullWidth: true
            ) {
                if navigator?.canOpen(.thread) == true {
                    navigator?.navigate(
                        .thread(.existing(GoatThreadRef(environmentId: linked.environmentId, threadId: linked.id)))
                    )
                } else {
                    viewModel.showFeedback("Linked thread: \(linked.title)", isError: false)
                }
            }
        } else {
            GoatPrimaryButton(
                "Work on PR",
                systemImage: "hammer",
                isFullWidth: true
            ) {
                launchPullRequestThread(
                    prompt: "Work on pull request #\(viewModel.target.number) in \(viewModel.target.repository)."
                )
            }
        }
    }

    private func launchPullRequestThread(prompt: String) {
        guard let navigator else { return }
        if navigator.canOpen(.thread) {
            let draft = GoatThreadDraft(
                environmentId: viewModel.target.environmentId,
                projectId: viewModel.target.projectId,
                defaultMachine: false,
                extras: [
                    "pullRequestNumber": "\(viewModel.target.number)",
                    "pullRequestRepository": viewModel.target.repository,
                    "prompt": prompt,
                ]
            )
            navigator.navigate(.thread(.draft(draft)))
        } else {
            viewModel.showFeedback(prompt, isError: false)
        }
    }
}

private struct PullRequestNavigationSubtitleModifier: ViewModifier {
    let subtitle: String

    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            content.navigationSubtitle(subtitle)
        } else {
            content
        }
    }
}
