import Foundation

/// The answers a question request sends, keyed by question id, or nil while a question is still unanswered (RN
/// buildPendingUserInputAnswers and resolvePendingUserInputAnswer, packages/goat2-client/src/shared/userInputDraft.ts
/// :79-207). A typed answer wins; otherwise a multi-select sends every chosen value in option order and a single choice
/// sends its value. Native questions carry no `required: false`, so every question needs an answer.
@MainActor
func inboxAnswerPayload(
    for item: InboxDecisionItem,
    selections: [String: Set<String>],
    customAnswers: [String: String]
) -> [String: ThreadUserInputAnswer]? {
    var payload: [String: ThreadUserInputAnswer] = [:]
    for question in item.questions {
        let key = InboxViewModel.draftKey(itemID: item.id, questionID: question.id)
        let custom = question.allowsCustomAnswer
            ? (customAnswers[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        if !custom.isEmpty {
            payload[question.id] = .text(custom)
            continue
        }
        let chosen = selections[key] ?? []
        let values = question.options.filter { chosen.contains($0.label) }.map(\.answerValue)
        guard let first = values.first else { return nil }
        payload[question.id] = question.multiSelect ? .choices(values) : .text(first)
    }
    return payload
}
