import Foundation

/// Inline approval and question decisions in the thread feed.
extension ThreadDetailViewModel {
    public func resolveInlineApproval(decisionID: String, action: InboxDecisionAction) async {
        guard !inFlightDecisionIDs.contains(decisionID) else { return }
        sendErrorMessage = nil
        // Fail closed if approval metadata is missing or already resolved.
        guard let matchingApproval = messages.compactMap(\.inlineApproval).first(where: { $0.decisionID == decisionID }),
              matchingApproval.resolutionLabel == nil else {
            sendErrorMessage = "Cannot resolve unknown or already-resolved approval \(decisionID)."
            return
        }

        let scopeKey = loadTaskKey
        inFlightDecisionIDs.insert(decisionID)
        ThreadDecisionInFlightBridge.shared.begin(decisionID, scopeKey: scopeKey)
        defer {
            inFlightDecisionIDs.remove(decisionID)
            ThreadDecisionInFlightBridge.shared.end(decisionID, scopeKey: scopeKey)
        }

        if action == .approve && matchingApproval.requiresBiometricApproval {
            let outcome = await biometricAuthorizer.authorizeApproval(
                reason: "Authenticate to approve: \(matchingApproval.title)"
            )
            switch outcome {
            case .authorized:
                break
            case .cancelled:
                sendErrorMessage = "Biometric approval cancelled."
                return
            case .denied(let reason), .unavailable(let reason):
                sendErrorMessage = reason
                return
            }
            // Revalidate against live thread detail after biometric prompt before dispatching.
            do {
                let liveDetail = try await client.loadThreadDetail(threadID: threadID, machineID: machineID)
                guard let current = liveDetail.messages.compactMap(\.inlineApproval).first(where: { $0.decisionID == decisionID }),
                      current == matchingApproval,
                      current.resolutionLabel == nil else {
                    sendErrorMessage = "Approval \(decisionID) changed or was already resolved before authorization completed."
                    return
                }
            } catch {
                sendErrorMessage = error.localizedDescription
                return
            }
        }
        do {
            try await client.resolveDecision(decisionID: decisionID, action: action)
            patchInlineApprovalResolution(
                decisionID: decisionID,
                label: action == .approve ? "Approved" : "Denied"
            )
            await refreshSilently()
        } catch {
            sendErrorMessage = error.localizedDescription
        }
    }

    public func answerInlineAsk(decisionID: String, answer: String) async {
        guard !inFlightDecisionIDs.contains(decisionID) else { return }
        let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        sendErrorMessage = nil

        // Fail closed if ask metadata is missing or already answered.
        guard let matchingAsk = messages.compactMap(\.askRequest).first(where: { $0.decisionID == decisionID }),
              matchingAsk.answeredText == nil else {
            sendErrorMessage = "Cannot answer unknown or already-answered question \(decisionID)."
            return
        }

        let scopeKey = loadTaskKey
        inFlightDecisionIDs.insert(decisionID)
        ThreadDecisionInFlightBridge.shared.begin(decisionID, scopeKey: scopeKey)
        defer {
            inFlightDecisionIDs.remove(decisionID)
            ThreadDecisionInFlightBridge.shared.end(decisionID, scopeKey: scopeKey)
        }

        do {
            try await client.answerDecision(decisionID: decisionID, answer: trimmed)
            inlineAskDrafts.removeValue(forKey: decisionID)
            patchInlineAskAnswer(decisionID: decisionID, answer: trimmed)
            await refreshSilently()
        } catch {
            sendErrorMessage = error.localizedDescription
        }
    }

    func patchInlineApprovalResolution(decisionID: String, label: String) {
        guard case .loaded(let existing) = loadState else { return }
        let updatedMessages = existing.messages.map { msg -> ThreadMessageItem in
            guard let approval = msg.inlineApproval, approval.decisionID == decisionID else { return msg }
            return ThreadMessageItem(
                id: msg.id,
                role: msg.role,
                authorLabel: msg.authorLabel,
                body: msg.body,
                timestampLabel: msg.timestampLabel,
                isStreaming: msg.isStreaming,
                toolCalls: msg.toolCalls,
                diffPreview: msg.diffPreview,
                inlineApproval: ThreadInlineApprovalCard(
                    decisionID: approval.decisionID,
                    title: approval.title,
                    summary: approval.summary,
                    requiresBiometricApproval: approval.requiresBiometricApproval,
                    resolutionLabel: label
                ),
                askRequest: msg.askRequest
            )
        }
        loadState = .loaded(
            existing.replacing(
                messages: updatedMessages,
                activeModelLabel: existing.activeModelLabel,
                composerConfig: composerConfig,
                outboxEntries: outboxEntries,
                isStreamingActive: existing.isStreamingActive,
                runState: existing.runState
            )
        )
    }

    func patchInlineAskAnswer(decisionID: String, answer: String) {
        guard case .loaded(let existing) = loadState else { return }
        let updatedMessages = existing.messages.map { msg -> ThreadMessageItem in
            guard let ask = msg.askRequest, ask.decisionID == decisionID else { return msg }
            return ThreadMessageItem(
                id: msg.id,
                role: msg.role,
                authorLabel: msg.authorLabel,
                body: msg.body,
                timestampLabel: msg.timestampLabel,
                isStreaming: msg.isStreaming,
                toolCalls: msg.toolCalls,
                diffPreview: msg.diffPreview,
                inlineApproval: msg.inlineApproval,
                askRequest: ThreadAskRequestCard(
                    decisionID: ask.decisionID,
                    question: ask.question,
                    options: ask.options,
                    allowCustomAnswer: ask.allowCustomAnswer,
                    answeredText: answer
                )
            )
        }
        loadState = .loaded(
            existing.replacing(
                messages: updatedMessages,
                activeModelLabel: existing.activeModelLabel,
                composerConfig: composerConfig,
                outboxEntries: outboxEntries,
                isStreamingActive: existing.isStreamingActive,
                runState: existing.runState
            )
        )
    }
}
