import Foundation
import XCTest
@testable import GoatMobileiOSCore

/// Inbox question answers go to the host through answerDecision(decisionID:answers:), shaped like RN's
/// buildPendingUserInputAnswers (packages/goat2-client/src/shared/userInputDraft.ts:79-207).
@MainActor
final class InboxAnswersTests: XCTestCase {
    private func question(
        _ id: String,
        options: [InboxQuestionOption] = [InboxQuestionOption(label: "A"), InboxQuestionOption(label: " B ", value: "b-value")],
        multiSelect: Bool = false,
        custom: Bool = true
    ) -> InboxQuestion {
        InboxQuestion(id: id, question: "Q \(id)", options: options, multiSelect: multiSelect, allowsCustomAnswer: custom)
    }

    private func item(_ questions: [InboxQuestion]) -> InboxDecisionItem {
        InboxDecisionItem(
            id: "ask-1", threadID: "t", kind: .userInput, title: "Pick", summary: "", sourceLabel: "m", ageLabel: "now",
            requiresBiometricApproval: false, machineID: "m", questions: questions
        )
    }

    private func key(_ question: String) -> String { InboxViewModel.draftKey(itemID: "ask-1", questionID: question) }

    /// A single choice sends the option's value, else its trimmed label.
    func testSingleChoiceSendsTheOptionValueOrTrimmedLabel() {
        let ask = item([question("one"), question("two")])
        let payload = inboxAnswerPayload(for: ask, selections: [key("one"): ["A"], key("two"): [" B "]], customAnswers: [:])
        XCTAssertEqual(payload, ["one": .text("A"), "two": .text("b-value")])
    }

    /// A multi-select sends every chosen value, in option order.
    func testMultiSelectSendsChoicesInOptionOrder() {
        let ask = item([question("many", multiSelect: true)])
        let payload = inboxAnswerPayload(for: ask, selections: [key("many"): [" B ", "A"]], customAnswers: [:])
        XCTAssertEqual(payload, ["many": .choices(["A", "b-value"])])
    }

    /// A typed answer wins over a selection; whitespace alone is no answer.
    func testCustomAnswerWinsAndBlankIsNoAnswer() {
        let ask = item([question("one")])
        XCTAssertEqual(
            inboxAnswerPayload(for: ask, selections: [key("one"): ["A"]], customAnswers: [key("one"): "  my own  "]),
            ["one": .text("my own")]
        )
        XCTAssertEqual(
            inboxAnswerPayload(for: ask, selections: [key("one"): ["A"]], customAnswers: [key("one"): "   "]),
            ["one": .text("A")]
        )
    }

    /// Every question needs an answer before anything is sent (RN keeps Submit answers disabled, answers === null).
    func testAnUnansweredQuestionHoldsBackTheWholeRequest() {
        let ask = item([question("one"), question("two")])
        XCTAssertNil(inboxAnswerPayload(for: ask, selections: [key("one"): ["A"]], customAnswers: [:]))
        XCTAssertNil(inboxAnswerPayload(for: ask, selections: [:], customAnswers: [:]))
    }

    /// The app's routes send the answers to the client and clear the drafts once sent.
    func testSubmitSendsAnswersThroughAnswerDecision() async throws {
        let client = TestGoatCoreClient()
        let workspace = WorkspaceViewModel(client: client, identity: .preview)
        let routes = InboxRoutes.workspaceDefault(workspace)
        XCTAssertNotNil(routes.answerUserInput)
        let ask = item([question("one")])
        let model = InboxViewModel(scheduler: ManualInboxUndoScheduler())
        model.questionSelections[key("one")] = ["A"]
        let sent = await model.submitAnswers(item: ask, routes: routes)
        XCTAssertTrue(sent)
        XCTAssertEqual(client.answeredDecisions, [.init(decisionID: "ask-1", answers: ["one": .text("A")])])
        XCTAssertNil(model.questionSelections[key("one")])
    }
}
