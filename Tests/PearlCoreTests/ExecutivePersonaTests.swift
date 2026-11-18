import XCTest
@testable import PearlCore

final class ExecutivePersonaTests: XCTestCase {

    func testExecutiveIsTheDefaultPersona() {
        let stateURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("persona_state.json")
        let engine = PersonaEngine(stateFileURL: stateURL)
        XCTAssertEqual(engine.activeMode, .executive)
        XCTAssertEqual(PearlConfig().activePersona, "executive")
    }

    func testExecutivePromptCarriesToneRulesAndExamplesWithinBudget() {
        let stateURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("persona_state.json")
        let prompt = PersonaEngine(stateFileURL: stateURL).systemPromptPrefix(for: .executive)
        XCTAssertTrue(prompt.contains("calm"))
        XCTAssertTrue(prompt.contains("concise"))
        XCTAssertTrue(prompt.contains("one to three sentences"))
        XCTAssertTrue(prompt.contains("deadpan"))
        XCTAssertTrue(prompt.contains("Examples:"))
        XCTAssertLessThan(prompt.count, 900, "On-device prompts must stay small")
    }

    func testExecutiveReplyIsNotDecoratedWithAQuip() {
        let stateURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("persona_state.json")
        let engine = PersonaEngine(stateFileURL: stateURL)
        engine.setMode(.executive)
        XCTAssertEqual(engine.decorateResponse("Reminder set."), "Reminder set.")
    }
}
