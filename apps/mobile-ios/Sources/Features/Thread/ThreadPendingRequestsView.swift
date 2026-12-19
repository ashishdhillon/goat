import SwiftUI

/// Pending approvals and questions above the composer (RN `ThreadDetailScreen.tsx:1784-1853`,
/// `PendingApprovalCard.tsx`, `PendingUserInputCard.tsx`, `PendingUserInputBody.tsx`, `PendingRequestPagerBar.tsx`).
public struct ThreadPendingRequestsView: View {
    @Bindable public var viewModel: ThreadDetailViewModel
    @State private var approvalIndex = 0
    @State private var questionIndex = 0
    @State private var questionCollapsed = false

    public init(viewModel: ThreadDetailViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        let approvals = ThreadPendingRequests.approvals(in: viewModel.messages)
        let questions = ThreadPendingRequests.questions(in: viewModel.messages)
        if !approvals.isEmpty || !questions.isEmpty {
            VStack(spacing: 12) {
                if let approval = approvals[safe: min(approvalIndex, approvals.count - 1)] {
                    VStack(spacing: 8) {
                        ThreadPendingPagerBar(label: "Pending approvals", index: $approvalIndex, count: approvals.count)
                        ThreadPendingApprovalCard(
                            approval: approval,
                            isResponding: viewModel.inFlightDecisionIDs.contains(approval.decisionID),
                            onRespond: { action in
                                Task { await viewModel.resolveInlineApproval(decisionID: approval.decisionID, action: action) }
                            }
                        )
                    }
                }
                if let question = questions[safe: min(questionIndex, questions.count - 1)] {
                    VStack(spacing: 8) {
                        ThreadPendingPagerBar(label: "Pending questions", index: $questionIndex, count: questions.count)
                        ThreadPendingQuestionCard(
                            question: question,
                            isCollapsed: $questionCollapsed,
                            isResponding: viewModel.inFlightDecisionIDs.contains(question.decisionID),
                            customAnswer: Binding(
                                get: { viewModel.inlineAskDrafts[question.decisionID] ?? "" },
                                set: { viewModel.inlineAskDrafts[question.decisionID] = $0 }
                            ),
                            onSubmit: { answer in
                                Task { await viewModel.answerInlineAsk(decisionID: question.decisionID, answer: answer) }
                            }
                        )
                        // A new request starts with nothing selected.
                        .id(question.decisionID)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

enum ThreadPendingRequests {
    static func approvals(in messages: [ThreadMessageItem]) -> [ThreadInlineApprovalCard] {
        messages.compactMap(\.inlineApproval).filter { $0.resolutionLabel == nil }
    }

    static func questions(in messages: [ThreadMessageItem]) -> [ThreadAskRequestCard] {
        messages.compactMap(\.askRequest).filter { $0.answeredText == nil }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

/// "Pending approvals  ‹ 1 / 3 ›", shown only with two or more requests (`PendingRequestPagerBar.tsx:21-23`).
struct ThreadPendingPagerBar: View {
    @Environment(\.goatPalette) private var palette
    let label: String
    @Binding var index: Int
    let count: Int

    var body: some View {
        if count > 1 {
            let position = min(count, max(1, index + 1))
            HStack {
                Text(label).font(.caption.weight(.medium)).foregroundStyle(palette.foregroundMuted.color)
                Spacer(minLength: 8)
                HStack(spacing: 4) {
                    pagerButton("chevron.left", label: "Previous request", disabled: position <= 1) { index = max(0, index - 1) }
                    Text("\(position) / \(count)")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(palette.foreground.color)
                        .frame(minWidth: 44)
                    pagerButton("chevron.right", label: "Next request", disabled: position >= count) { index = min(count - 1, index + 1) }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(palette.card.color))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(palette.border.color, lineWidth: GoatTokens.Layout.borderWidth))
        }
    }

    private func pagerButton(_ symbol: String, label: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.foreground.color)
                .frame(minWidth: 36, minHeight: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.35 : 1)
        .accessibilityLabel(label)
    }
}

/// RN `PendingApprovalCard` default presentation: "Approval needed", the request, Allow once / Allow session / Decline.
struct ThreadPendingApprovalCard: View {
    @Environment(\.goatPalette) private var palette
    let approval: ThreadInlineApprovalCard
    let isResponding: Bool
    let onRespond: (InboxDecisionAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 12) {
                Label {
                    Text("Approval needed").font(.caption.weight(.medium))
                } icon: {
                    Image(systemName: "exclamationmark.shield").font(.system(size: 13))
                }
                .foregroundStyle(palette.warning.color)
                .accessibilityAddTraits(.isHeader)
                Text(approval.title).font(.title3.weight(.bold)).foregroundStyle(palette.foreground.color)
            }
            if !approval.summary.isEmpty {
                Text(approval.summary)
                    .font(.subheadline)
                    .foregroundStyle(palette.foregroundMuted.color)
                    .textSelection(.enabled)
            }
            VStack(alignment: .leading, spacing: 12) {
                ThreadWrappingButtons {
                    decision("Allow once", action: .approve, primary: true)
                    decision("Allow session", action: .approveForSession, primary: false)
                    decision("Decline", action: .deny, primary: false)
                }
                if isResponding {
                    Text("Waiting for thread update…").font(.caption).foregroundStyle(palette.foregroundMuted.color)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(ThreadRNFeedStyle.cardAlt(for: palette).color))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(palette.border.color, lineWidth: GoatTokens.Layout.borderWidth))
    }

    private func decision(_ title: String, action: InboxDecisionAction, primary: Bool) -> some View {
        let colors = primary
            ? ThreadMessageCardView.primaryActionColors(palette: palette, isDisabled: isResponding)
            : ThreadMessageCardView.secondaryActionColors(palette: palette, isDisabled: isResponding)
        return Button { onRespond(action) } label: {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(colors.foreground.color)
                .padding(.horizontal, 14)
                .frame(minHeight: 36)
                .background(Capsule().fill(colors.background.color))
        }
        .buttonStyle(.plain)
        .disabled(isResponding)
    }
}

/// Buttons that wrap to a new line when they do not fit (RN `flex-row flex-wrap gap-2`).
struct ThreadWrappingButtons<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { content() }
            VStack(alignment: .leading, spacing: 8) { content() }
        }
    }
}

/// RN `PendingUserInputCard`: a collapsed "User input needed · 1 question" bar or the open card with the options,
/// "Or type a custom answer" and "Submit answers". Choosing an option selects it; Submit answers sends.
struct ThreadPendingQuestionCard: View {
    @Environment(\.goatPalette) private var palette
    let question: ThreadAskRequestCard
    @Binding var isCollapsed: Bool
    let isResponding: Bool
    @Binding var customAnswer: String
    let onSubmit: (String) -> Void
    @State private var selectedOption: String?

    private var answer: String? {
        let custom = customAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.isEmpty ? selectedOption : custom
    }

    var body: some View {
        if isCollapsed {
            Button { withAnimation(.snappy(duration: 0.22)) { isCollapsed = false } } label: {
                HStack(spacing: 8) {
                    Image(systemName: "questionmark.bubble").font(.system(size: 13))
                    Text("User input needed").font(.caption.weight(.medium))
                    Text("1 question").font(.caption).foregroundStyle(palette.foregroundMuted.color)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up").font(.system(size: 12, weight: .semibold)).foregroundStyle(palette.iconMuted.color)
                }
                .foregroundStyle(ThreadRNFeedStyle.footerSecondaryInk(for: palette).color)
                .padding(.leading, 16)
                .padding(.trailing, 12)
                .frame(minHeight: 40)
                .background(Capsule().fill(ThreadRNFeedStyle.cardAlt(for: palette).color))
                .overlay(Capsule().strokeBorder(palette.border.color, lineWidth: GoatTokens.Layout.borderWidth))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Expand user input, 1 question")
        } else {
            card
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { withAnimation(.snappy(duration: 0.22)) { isCollapsed = true } } label: {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label { Text("User input needed").font(.caption.weight(.medium)) } icon: {
                            Image(systemName: "questionmark.bubble").font(.system(size: 13))
                        }
                        .foregroundStyle(ThreadRNFeedStyle.footerSecondaryInk(for: palette).color)
                        Text("Fill in the pending answers").font(.title3.weight(.bold)).foregroundStyle(palette.foreground.color)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.iconMuted.color)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(palette.recessedTray.color))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Collapse user input")

            VStack(alignment: .leading, spacing: 8) {
                Text(question.question).font(.subheadline).foregroundStyle(palette.foreground.color)
                ForEach(question.options, id: \.self) { option in
                    optionRow(option)
                }
                if question.allowCustomAnswer {
                    TextField("Or type a custom answer", text: $customAnswer, axis: .vertical)
                        .font(.subheadline)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 48)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(ThreadRNFeedStyle.customAnswerInputBg(for: palette).color))
                        .disabled(isResponding)
                        // Typing an answer replaces the chosen option; choosing an option clears the typed one.
                        .onChange(of: customAnswer) { _, typed in
                            if !typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { selectedOption = nil }
                        }
                }
            }

            let colors = answer == nil
                ? ThreadMessageCardView.secondaryActionColors(palette: palette, isDisabled: isResponding)
                : ThreadMessageCardView.primaryActionColors(palette: palette, isDisabled: isResponding)
            Button { if let answer { onSubmit(answer) } } label: {
                Text("Submit answers")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(colors.foreground.color)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(Capsule().fill(colors.background.color))
            }
            .buttonStyle(.plain)
            .disabled(answer == nil || isResponding)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(ThreadRNFeedStyle.cardAlt(for: palette).color))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(palette.border.color, lineWidth: GoatTokens.Layout.borderWidth))
    }

    private func optionRow(_ option: String) -> some View {
        let selected = selectedOption == option
        return Button {
            selectedOption = selected ? nil : option
            if !selected { customAnswer = "" }
        } label: {
            HStack(spacing: 12) {
                Text(option)
                    .font(.subheadline.weight(selected ? .bold : .medium))
                    .foregroundStyle(selected ? palette.foreground.color : ThreadRNFeedStyle.footerSecondaryInk(for: palette).color)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if selected {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 18)).foregroundStyle(palette.primary.color)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 48)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(selected ? palette.primary.color.opacity(0.1) : ThreadRNFeedStyle.customAnswerInputBg(for: palette).color)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(selected ? palette.primary.color : palette.border.color, lineWidth: GoatTokens.Layout.borderWidth)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isResponding)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

