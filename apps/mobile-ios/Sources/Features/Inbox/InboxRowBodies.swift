import SwiftUI

/// Expanded row bodies for the five RN kinds (`InboxTabScreen.tsx` accordion).
struct InboxExpandedBody: View {
    @Environment(\.goatPalette) private var palette
    @Bindable var viewModel: InboxViewModel
    let item: InboxDecisionItem
    let queue: [InboxDecisionItem]
    let routes: InboxRoutes
    let client: any GoatCoreClientProtocol
    let onRefresh: @MainActor () async -> Void
    let onOpenThread: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let parent = item.parentTitle, !parent.isEmpty {
                Text("Asked by an agent in \(parent)")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.foregroundMuted.color)
            }
            if item.routedToParent {
                Text("\(item.parentTitle ?? "Its parent agent") is handling this first. You can still answer.")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.foregroundMuted.color)
            }
            if let escalation = item.escalation {
                Text("Handed to you by \(escalation.by): \(escalation.reason)")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.foregroundMuted.color)
            }
            switch item.kind {
            case .approval:
                approvalBody
            case .userInput:
                questionBody
            case .decision:
                decisionBody
            case .secret:
                secretBody
            case .handoff:
                handoffBody
            }
            if let error = viewModel.itemErrors[item.id] {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.danger.color)
            }
            Button(action: onOpenThread) {
                Text("Open thread")
                    .font(.system(size: 12, weight: .medium))
                    .underline()
                    .foregroundStyle(palette.foregroundMuted.color)
                    .frame(minHeight: GoatTokens.Layout.minTouchTarget, alignment: .leading)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RNWorkspaceSurfaces.cardAlt(for: palette))
        .overlay(alignment: .top) {
            Rectangle().fill(palette.border.color.opacity(0.7)).frame(height: GoatTokens.Layout.borderWidth)
        }
    }

    private var approvalBody: some View {
        let request = item.approval ?? InboxApprovalRequest()
        let options = request.options.isEmpty ? InboxApprovalRequest.defaultOptions : request.options
        let disabled = !request.isLive || viewModel.inFlightItemIDs.contains(item.id)
        return VStack(alignment: .leading, spacing: 12) {
            if request.detail != nil || request.reason != nil {
                VStack(alignment: .leading, spacing: 6) {
                    if let detail = request.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(palette.foreground.color)
                            .textSelection(.enabled)
                    }
                    if let reason = request.reason, !reason.isEmpty {
                        Text(reason)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.foregroundMuted.color)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.screen.color)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            FlowPills(options: options, disabled: disabled) { option in
                let action: InboxDecisionAction = switch option.decision {
                case .accept: .approve
                case .acceptForSession: .approveForSession
                case .decline: .deny
                }
                viewModel.stageApproval(
                    item: item,
                    action: action,
                    queue: queue,
                    client: client,
                    onCommitted: onRefresh
                )
            }
        }
    }

    private var questionBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(item.questions) { question in
                VStack(alignment: .leading, spacing: 8) {
                    if let header = question.header, !header.isEmpty {
                        Text(header)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.foregroundMuted.color)
                    }
                    Text(question.question)
                        .font(.system(size: 14))
                        .foregroundStyle(palette.foreground.color)
                    ForEach(question.options, id: \.label) { option in
                        questionOption(question: question, option: option)
                    }
                    if question.allowsCustomAnswer {
                        InboxCustomAnswerField(
                            placeholder: "Or type a custom answer",
                            text: customBinding(question.id)
                        )
                    }
                }
            }
            let ready = hasAnswer
            InboxSubmitPill(title: waitingTitle(idle: "Submit answers"), isEnabled: ready) {
                Task { _ = await viewModel.submitAnswers(item: item, routes: routes) }
            }
        }
    }

    private var decisionBody: some View {
        let decision = item.decision
        let selected = viewModel.decisionOptionIDs[item.id] ?? decision?.recommendedOptionID
        return VStack(alignment: .leading, spacing: 12) {
            Text(decision?.title ?? item.title)
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(palette.foreground.color)
            if let context = decision?.context, !context.isEmpty {
                Text(context)
                    .font(.system(size: 14))
                    .foregroundStyle(palette.foregroundMuted.color)
            }
            ForEach(decision?.options ?? []) { option in
                let isSelected = selected == option.id
                Button {
                    viewModel.decisionOptionIDs[item.id] = option.id
                } label: {
                    Text(option.label + (decision?.recommendedOptionID == option.id ? " (recommended)" : ""))
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(isSelected ? palette.primaryForeground.color : palette.foreground.color)
                        .frame(maxWidth: .infinity, minHeight: GoatTokens.Layout.minTouchTarget)
                        .background(isSelected ? palette.primary.color : palette.groupedCard.color)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            if let selected, let consequence = decision?.options.first(where: { $0.id == selected })?.consequence {
                Text(consequence)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.foregroundMuted.color)
            }
            InboxSubmitPill(
                title: waitingTitle(idle: "Submit decision", busy: "Waiting for the decision to update…"),
                isEnabled: selected != nil && !viewModel.inFlightItemIDs.contains(item.id)
            ) {
                Task {
                    if await viewModel.submitDecision(item: item, using: client) {
                        await onRefresh()
                    }
                }
            }
        }
    }

    private var secretBody: some View {
        let secret = item.secret
        return VStack(alignment: .leading, spacing: 12) {
            Text(secret?.label ?? "Secret")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(palette.foreground.color)
            if let reason = secret?.reason, !reason.isEmpty {
                Text(reason)
                    .font(.system(size: 14))
                    .foregroundStyle(palette.foregroundMuted.color)
            }
            secretFields(secret)
            InboxSubmitPill(title: "Save securely", isEnabled: !viewModel.inFlightItemIDs.contains(item.id)) {
                Task { _ = await viewModel.submitSecret(item: item, routes: routes, declined: false) }
            }
            if let note = secret?.privacyNote, !note.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "lock")
                        .font(.system(size: 12))
                        .accessibilityHidden(true)
                    Text(note)
                        .font(.system(size: 12))
                }
                .foregroundStyle(palette.foregroundMuted.color)
            }
            Button {
                Task { _ = await viewModel.submitSecret(item: item, routes: routes, declined: true) }
            } label: {
                Text("Decline")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.foreground.color)
                    .frame(minHeight: GoatTokens.Layout.minTouchTarget)
            }
            .buttonStyle(.plain)
        }
    }

    private var handoffBody: some View {
        let handoff = item.handoff
        let meta: String = {
            switch handoff?.target {
            case .desktop: return "Desktop · \(handoff?.stateLabel ?? "")"
            case .browser: return "Browser · \(handoff?.stateLabel ?? "")"
            default: return "\(handoff?.kindLabel ?? "Handoff") · \(handoff?.stateLabel ?? "")"
            }
        }()
        return VStack(alignment: .leading, spacing: 12) {
            Text(handoff?.title ?? item.title)
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(palette.foreground.color)
            if let reason = handoff?.reason, !reason.isEmpty {
                Text(reason)
                    .font(.system(size: 14))
                    .foregroundStyle(palette.foregroundMuted.color)
            }
            Text(meta)
                .font(.system(size: 12))
                .foregroundStyle(palette.foregroundMuted.color)
            if handoff?.target == .desktop || handoff?.target == .browser {
                Text(handoff?.target == .desktop
                    ? "Finish this step on the computer running GOAT, then confirm below."
                    : "Finish this step in the agent's browser tab, then confirm below.")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.foregroundMuted.color)
            }
            InboxSubmitPill(title: "Review request", isEnabled: !viewModel.inFlightItemIDs.contains(item.id)) {
                Task { _ = await viewModel.respondHandoff(item: item, response: .review, routes: routes) }
            }
            Button {
                Task { _ = await viewModel.respondHandoff(item: item, response: .decline, routes: routes) }
            } label: {
                Text("Decline")
                    .font(.system(size: 12, weight: .medium))
                    .frame(minHeight: GoatTokens.Layout.minTouchTarget)
            }
            .buttonStyle(.plain)
            if handoff?.canCancel == true {
                Button {
                    Task { _ = await viewModel.respondHandoff(item: item, response: .cancel, routes: routes) }
                } label: {
                    Text("Cancel request")
                        .font(.system(size: 12, weight: .medium))
                        .frame(minHeight: GoatTokens.Layout.minTouchTarget)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var hasAnswer: Bool {
        for question in item.questions {
            if !(viewModel.questionSelections[question.id] ?? []).isEmpty { return true }
            let custom = viewModel.customAnswers[question.id] ?? ""
            if !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        }
        return false
    }

    private func waitingTitle(idle: String, busy: String = "Waiting for thread update…") -> String {
        viewModel.inFlightItemIDs.contains(item.id) ? busy : idle
    }

    private func customBinding(_ questionID: String) -> Binding<String> {
        Binding(
            get: { viewModel.customAnswers[questionID] ?? "" },
            set: { viewModel.customAnswers[questionID] = $0 }
        )
    }

    private func questionOption(question: InboxQuestion, option: InboxQuestionOption) -> some View {
        let selected = viewModel.questionSelections[question.id]?.contains(option.label) == true
        return Button {
            var current = viewModel.questionSelections[question.id] ?? []
            if question.multiSelect {
                if current.contains(option.label) { current.remove(option.label) } else { current.insert(option.label) }
            } else {
                current = selected ? [] : [option.label]
            }
            viewModel.questionSelections[question.id] = current
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(palette.foreground.color)
                    if let description = option.description, !description.isEmpty {
                        Text(description)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.foregroundMuted.color)
                    }
                }
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(palette.primary.color)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 48)
            .background(selected ? palette.primary.color.opacity(0.1) : palette.groupedCard.color)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(selected ? palette.primary.color : palette.border.color, lineWidth: GoatTokens.Layout.borderWidth)
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func secretFields(_ secret: InboxSecretRequest?) -> some View {
        switch secret?.requestKind {
        case .login:
            InboxCustomAnswerField(placeholder: "Username", text: secretBinding(\InboxViewModel.secretUsernames))
            InboxCustomAnswerField(placeholder: "Password", text: secretBinding(\InboxViewModel.secretPasswords))
            InboxCustomAnswerField(
                placeholder: "Authenticator setup key (optional)",
                text: secretBinding(\InboxViewModel.secretAuthenticators)
            )
        case .card:
            InboxCustomAnswerField(placeholder: secret?.placeholder ?? "Card number", text: secretBinding(\InboxViewModel.secretValues))
        default:
            InboxCustomAnswerField(
                placeholder: secret?.placeholder ?? "Paste the secret",
                text: secretBinding(\InboxViewModel.secretValues)
            )
        }
    }

    private func secretBinding(_ keyPath: ReferenceWritableKeyPath<InboxViewModel, [String: String]>) -> Binding<String> {
        Binding(
            get: { viewModel[keyPath: keyPath][item.id] ?? "" },
            set: { viewModel[keyPath: keyPath][item.id] = $0 }
        )
    }
}

private struct FlowPills: View {
    @Environment(\.goatPalette) private var palette
    let options: [InboxApprovalOption]
    let disabled: Bool
    let onSelect: (InboxApprovalOption) -> Void

    var body: some View {
        HStack(spacing: 8) {
            ForEach(options, id: \.decision) { option in
                let primary = option.decision == .accept
                Button {
                    onSelect(option)
                } label: {
                    Text(option.label)
                        .font(.system(size: 12, weight: primary ? .semibold : .medium))
                        .foregroundStyle(primary ? palette.primaryForeground.color : palette.foreground.color)
                        .padding(.horizontal, 16)
                        .frame(minHeight: GoatTokens.Layout.minTouchTarget)
                        .background(primary ? palette.primary.color : palette.groupedCard.color)
                        .clipShape(Capsule())
                        .overlay {
                            if !primary {
                                Capsule().stroke(palette.border.color, lineWidth: GoatTokens.Layout.borderWidth)
                            }
                        }
                }
                .buttonStyle(.plain)
                .disabled(disabled)
                .opacity(disabled ? 0.5 : 1)
            }
        }
    }
}
