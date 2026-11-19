import XCTest
@testable import PearlCore

/// The executive persona must not teach the on-device model to claim actions it did not perform.
final class PersonaTruthfulnessTests: XCTestCase {

    private func executivePrompt() -> String {
        let stateURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("persona_state.json")
        return PersonaEngine(stateFileURL: stateURL).systemPromptPrefix(for: .executive)
    }

    func testExecutiveExamplesNeverDescribePerformingAnAction() {
        let prompt = executivePrompt()
        for forbidden in ["Remind me", "Reminder set", "5 PM", "Sam", "as one does", "I'll nudge", "keep things quiet"] {
            XCTAssertFalse(prompt.contains(forbidden), "Persona example still teaches '\(forbidden)'")
        }
    }

    func testExecutivePromptCarriesTheNoFalseActionRule() {
        let prompt = executivePrompt()
        XCTAssertTrue(prompt.contains(
            "Never say you did something (set, created, sent, scheduled, moved, opened) unless a tool result in this turn confirms it."
        ))
    }

    func testExecutivePromptStaysWithinBudgetWithTheNewRule() {
        XCTAssertLessThan(executivePrompt().count, 900)
    }

    func testChatRulesForbidInventedPersonalDataAndUnconfirmedActions() {
        XCTAssertTrue(PersonaEngine.chatRules.contains("Never invent the user's reminders, calendar events or schedule"))
        XCTAssertTrue(PersonaEngine.chatRules.contains("Never say an action was done unless a tool result in this turn confirms it."))
    }
}
