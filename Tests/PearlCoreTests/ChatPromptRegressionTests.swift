import XCTest
@testable import PearlCore

/// Regression coverage for the conversational prompt path: a plain joke must not inherit device state
/// from memory, and the instructions must tell the on-device model to answer chat directly.
final class ChatPromptRegressionTests: XCTestCase {

    private let staleAudioMemory = """
    ### Relevant Memory Context
    - (2026-11-13) [2026-11-13 05:05 — Reflection] Rosso switched my primary mode to pure silent text. Removing all voice control and audio playback for a fast, quiet terminal workflow.
    - (2026-11-14) Working on Pearl V2 assistant on MacBook Neo
    """

    private func executivePersona() -> String {
        let stateURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("persona_state.json")
        return PersonaEngine(stateFileURL: stateURL).systemPromptPrefix(for: .executive)
    }

    func testAssembledInstructionsCarryTheAlwaysAnswerChatRule() {
        let system = AssistantPipeline.assembleSystemPrompt(
            persona: executivePersona(),
            specialistName: nil,
            specialistDirective: nil
        )
        XCTAssertTrue(system.contains("You can always answer general questions, jokes, small talk"))
        XCTAssertTrue(system.contains("Tools are optional"))
        XCTAssertTrue(system.contains("Never claim a capability is unavailable unless a tool call actually failed"))
        XCTAssertTrue(system.contains("Retrieved memory is background about the user, not live device status"))
    }

    func testChatRulesFollowThePersonaAndSpecialistDirectiveIsKept() {
        let system = AssistantPipeline.assembleSystemPrompt(
            persona: "PERSONA",
            specialistName: "Analyst",
            specialistDirective: "DIRECTIVE"
        )
        XCTAssertTrue(system.hasPrefix("PERSONA"))
        XCTAssertTrue(system.contains("[Specialist Mode: Analyst]\nDIRECTIVE"))
        XCTAssertTrue(system.hasSuffix(PersonaEngine.chatRules))
    }

    func testExecutivePersonaPrefixStaysWithinBudgetAndNoLongerModelsMuting() {
        let persona = executivePersona()
        XCTAssertLessThan(persona.count, 900)
        XCTAssertFalse(persona.contains("Muted."), "The persona example must not teach the model to talk about mute state")
    }

    func testJokeTurnHasNoDeviceStateLinesFromMemory() {
        let utterance = "tell me a one line joke"
        let turnContext = AssistantPipeline.assembleTurnContext(memorySection: staleAudioMemory, utterance: utterance)
        let turnPrompt = AppleFMProvider.composeTurnPrompt(utterance, turnContext: turnContext)

        let lower = turnPrompt.lowercased()
        for cue in ["volume", "mute", "audio", "voice", "battery", "speaker"] {
            XCTAssertFalse(lower.contains(cue), "Joke turn leaked device-state cue '\(cue)': \(turnPrompt)")
        }
        XCTAssertTrue(lower.contains("pearl v2 assistant"), "Non-device memory should still reach chat turns")
        XCTAssertTrue(turnPrompt.hasSuffix("User: \(utterance)"))
    }

    func testDeviceQuestionKeepsDeviceMemory() {
        let turnContext = AssistantPipeline.assembleTurnContext(
            memorySection: staleAudioMemory,
            utterance: "is the audio muted"
        )
        XCTAssertTrue(turnContext?.contains("Removing all voice control and audio playback") ?? false)
    }

    func testTimeQuestionGetsLocalClockAndNoMemoryNoise() {
        let fixed = Date(timeIntervalSince1970: 1_731_900_000)
        let turnContext = AssistantPipeline.assembleTurnContext(
            memorySection: nil,
            utterance: "what time is it",
            now: fixed
        ) ?? ""
        XCTAssertTrue(turnContext.hasPrefix("Now: "))
        XCTAssertTrue(turnContext.contains("2024"), "The Now line carries today's date")
        XCTAssertFalse(turnContext.lowercased().contains("volume"))
    }

    func testJokeTurnWithoutMemoryCarriesOnlyTheNowLine() {
        let turnContext = AssistantPipeline.assembleTurnContext(memorySection: nil, utterance: "tell me a one line joke")
        XCTAssertTrue(turnContext?.hasPrefix("Now: ") ?? false, "Every model turn carries the current date")
        XCTAssertFalse(turnContext?.contains("Relevant Memory") ?? true)
    }
}
