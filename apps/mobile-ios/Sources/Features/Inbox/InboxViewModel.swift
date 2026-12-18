import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

/// Inbox presentation for RN `InboxTabScreen.tsx`: kind filters, one open row, staged approval undo.
@Observable
@MainActor
public final class InboxViewModel {
    public var viewMode: InboxViewMode = .grouped
    public var kindFilter: InboxKindFilter = .all
    public var selectedMachineID: String?
    public var focusIndex: Int = 0
    public var expandedItemID: String?
    public var decisionOptionIDs: [String: String] = [:]
    public var questionSelections: [String: Set<String>] = [:]
    public var customAnswers: [String: String] = [:]
    public var secretValues: [String: String] = [:]
    public var secretUsernames: [String: String] = [:]
    public var secretPasswords: [String: String] = [:]
    public var secretAuthenticators: [String: String] = [:]
    /// Card field drafts keyed by item id, then RN CARD_FIELDS id.
    public var secretCardFields: [String: [String: String]] = [:]
    public private(set) var inFlightItemIDs: Set<String> = []
    public private(set) var actionErrorMessage: String?
    public private(set) var itemErrors: [String: String] = [:]

    public let staged: InboxStagedApprovals

    public init(scheduler: any InboxUndoScheduling = TaskInboxUndoScheduler()) {
        staged = InboxStagedApprovals(scheduler: scheduler)
    }

    public enum InboxThreadOpenResolution: Sendable, Equatable {
        case resolved(threadID: String, machineID: String?)
        case ambiguous(message: String)
    }

    public func resolveThreadOpen(
        for item: InboxDecisionItem,
        in snapshot: WorkspaceSnapshot?
    ) -> InboxThreadOpenResolution {
        let state = resolveHostState(for: item, in: snapshot)
        if let exactMachineID = state.resolved {
            return .resolved(threadID: item.threadID, machineID: exactMachineID)
        }
        if state.isAmbiguous {
            return .ambiguous(
                message: "Cannot open \"\(item.title)\" because multiple machines match thread \(item.threadID)."
            )
        }
        return .resolved(threadID: item.threadID, machineID: snapshot?.activeMachine?.id)
    }

    public func reportActionError(_ message: String) {
        actionErrorMessage = message
    }

    public func resolvedMachineID(
        for item: InboxDecisionItem,
        in snapshot: WorkspaceSnapshot?
    ) -> String? {
        resolveHostState(for: item, in: snapshot).resolved
    }

    public func filteredItems(
        from items: [InboxDecisionItem],
        in snapshot: WorkspaceSnapshot? = nil
    ) -> [InboxDecisionItem] {
        items.filter { matchesMachineAndKind($0, in: snapshot) }
    }

    public func matchesMachineAndKind(
        _ item: InboxDecisionItem,
        in snapshot: WorkspaceSnapshot? = nil
    ) -> Bool {
        if let selectedMachineID, !selectedMachineID.isEmpty {
            guard resolvedMachineID(for: item, in: snapshot) == selectedMachineID else {
                return false
            }
        }
        return kindFilter.matches(item.kind)
    }

    public func focusedItem(
        in items: [InboxDecisionItem],
        snapshot: WorkspaceSnapshot? = nil
    ) -> (item: InboxDecisionItem, position: Int, total: Int)? {
        let ordered = filteredItems(from: items, in: snapshot)
        guard !ordered.isEmpty else { return nil }
        let safeIndex = focusIndex % ordered.count
        return (ordered[safeIndex], safeIndex + 1, ordered.count)
    }

    public func advanceFocus(
        in items: [InboxDecisionItem],
        snapshot: WorkspaceSnapshot? = nil
    ) {
        let total = filteredItems(from: items, in: snapshot).count
        guard total > 0 else { return }
        focusIndex = (focusIndex + 1) % total
    }

    public func clearFilters() {
        kindFilter = .all
        selectedMachineID = nil
        focusIndex = 0
    }

    public func toggleRow(_ id: String) {
        expandedItemID = expandedItemID == id ? nil : id
    }

    public var stagedUndoLabels: [String: String] { staged.undoLabels }

    public func stageApproval(
        item: InboxDecisionItem,
        action: InboxDecisionAction,
        queue: [InboxDecisionItem],
        client: any GoatCoreClientProtocol,
        onCommitted: @escaping @MainActor () async -> Void = {}
    ) {
        #if os(iOS)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
        staged.stage(item: item, action: action, queue: queue) { [weak self, client] itemID, stagedAction in
            do {
                try await client.resolveDecision(decisionID: itemID, action: stagedAction)
                await onCommitted()
            } catch {
                self?.itemErrors[itemID] = error.localizedDescription
                self?.actionErrorMessage = error.localizedDescription
            }
        }
        expandedItemID = staged.expandedID
    }

    public func undoStaged(itemID: String) {
        staged.undo(itemID: itemID)
        expandedItemID = staged.expandedID
    }

    /// Focus view approvals answer at once (RN `PendingApprovalCard` respond, `InboxTabScreen.tsx:1143-1149`);
    /// only the grouped accordion stages with undo.
    public func respondApprovalNow(
        item: InboxDecisionItem,
        action: InboxDecisionAction,
        client: any GoatCoreClientProtocol
    ) async -> Bool {
        await perform(itemID: item.id) {
            try await client.resolveDecision(decisionID: item.id, action: action)
        }
    }

    public func flushStaged() async {
        await staged.flush()
    }

    public func submitDecision(
        item: InboxDecisionItem,
        using client: any GoatCoreClientProtocol
    ) async -> Bool {
        let optionID = decisionOptionIDs[item.id] ?? item.decision?.recommendedOptionID
        guard let optionID, !optionID.isEmpty else {
            itemErrors[item.id] = "Choose an option before submitting."
            return false
        }
        return await perform(itemID: item.id) {
            try await client.answerDecision(decisionID: item.id, answer: optionID)
        }
    }

    public func submitAnswers(
        item: InboxDecisionItem,
        routes: InboxRoutes
    ) async -> Bool {
        let answers = item.questions.map { question in
            InboxUserInputAnswer(
                questionID: question.id,
                selectedLabels: Array(questionSelections[question.id] ?? []).sorted(),
                customAnswer: customAnswers[question.id]
            )
        }
        let hasAnswer = answers.contains { answer in
            !answer.selectedLabels.isEmpty || !(answer.customAnswer ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard hasAnswer else {
            itemErrors[item.id] = "Choose or type an answer before submitting."
            return false
        }
        return await perform(itemID: item.id) {
            try await routes.answerUserInput(item.id, answers)
        }
    }

    public func submitSecret(
        item: InboxDecisionItem,
        routes: InboxRoutes,
        declined: Bool
    ) async -> Bool {
        let submission = InboxSecretSubmission(
            value: secretValues[item.id],
            username: secretUsernames[item.id],
            password: secretPasswords[item.id],
            authenticatorKey: secretAuthenticators[item.id],
            card: secretCardFields[item.id] ?? [:],
            declined: declined
        )
        return await perform(itemID: item.id) {
            try await routes.answerSecretRequest(item.id, submission)
        }
    }

    public func respondHandoff(
        item: InboxDecisionItem,
        response: InboxHandoffResponse,
        routes: InboxRoutes
    ) async -> Bool {
        await perform(itemID: item.id) {
            try await routes.respondHandoff(item.id, response)
        }
    }

    private func perform(itemID: String, operation: () async throws -> Void) async -> Bool {
        guard !inFlightItemIDs.contains(itemID) else { return false }
        inFlightItemIDs.insert(itemID)
        itemErrors[itemID] = nil
        defer { inFlightItemIDs.remove(itemID) }
        do {
            try await operation()
            return true
        } catch {
            itemErrors[itemID] = error.localizedDescription
            actionErrorMessage = error.localizedDescription
            return false
        }
    }

    private func resolveHostState(
        for item: InboxDecisionItem,
        in snapshot: WorkspaceSnapshot?
    ) -> (resolved: String?, isAmbiguous: Bool) {
        if let machineID = item.machineID?.trimmingCharacters(in: .whitespacesAndNewlines), !machineID.isEmpty {
            return (machineID, false)
        }
        let machines = snapshot?.machines ?? []
        let threads = snapshot?.threads ?? []

        func canonicalIDs(for raw: String) -> Set<String> {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return [] }
            let byID = machines.filter { $0.id == trimmed }.map(\.id)
            if !byID.isEmpty { return Set(byID) }
            let byName = machines.filter { $0.name == trimmed }.map(\.id)
            if !byName.isEmpty { return Set(byName) }
            return [trimmed]
        }

        let segments = item.sourceLabel
            .components(separatedBy: "·")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var sourceMachineIDs = Set<String>()
        for segment in segments {
            let matched = machines
                .filter { $0.id == segment || $0.name == segment }
                .map(\.id)
            sourceMachineIDs.formUnion(matched)
        }

        var linkedMachineIDs = Set<String>()
        for thread in threads where thread.id == item.threadID && !thread.machineID.isEmpty {
            linkedMachineIDs.formUnion(canonicalIDs(for: thread.machineID))
        }

        if !linkedMachineIDs.isEmpty {
            if !sourceMachineIDs.isEmpty {
                let intersection = sourceMachineIDs.intersection(linkedMachineIDs)
                if intersection.count == 1, let exact = intersection.first {
                    return (exact, false)
                }
                return (nil, true)
            }
            if linkedMachineIDs.count == 1, let uniqueLinked = linkedMachineIDs.first {
                return (uniqueLinked, false)
            }
            return (nil, true)
        }

        if sourceMachineIDs.count == 1, let exactSource = sourceMachineIDs.first {
            return (exactSource, false)
        }
        if sourceMachineIDs.count > 1 {
            return (nil, true)
        }
        if machines.isEmpty {
            return (segments.last, false)
        }
        return (nil, false)
    }
}

