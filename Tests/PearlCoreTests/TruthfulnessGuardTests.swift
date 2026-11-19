import XCTest
@testable import PearlCore

/// Truthfulness guards: no false action claims, grounded personal data, dated context, plain errors,
/// instant offline refusals, and a spoken form for every reply.
final class TruthfulnessGuardTests: XCTestCase {

    private func fixedNow() -> Date {
        let components = DateComponents(year: 2026, month: 11, day: 19, hour: 14, minute: 5)
        return Calendar.current.date(from: components)!
    }

    // MARK: - 2. Action-claim guard

    func testFalseReminderClaimIsReplacedWithHonestOffer() {
        let reply = ActionClaimGuard.check(
            reply: "Reminder set for 5 PM to call Sam.",
            utterance: "Remind me to call Sam at five.",
            toolSucceeded: false
        )
        XCTAssertEqual(reply, "I haven't done that yet \u{2014} want me to set a reminder to call Sam at five?")
    }

    func testClaimIsKeptWhenAToolSucceededThisTurn() {
        let original = "I've set a reminder for 5 PM."
        XCTAssertEqual(
            ActionClaimGuard.check(reply: original, utterance: "remind me at five", toolSucceeded: true),
            original
        )
    }

    func testVariousPastTenseClaimsAreCaught() {
        let claims = [
            "I created the folder on your Desktop.",
            "I added it to your list.",
            "The email has been sent.",
            "The timer is scheduled.",
            "Done.",
            "All set!",
            "I moved those files.",
            "I've opened Safari for you."
        ]
        for claim in claims {
            let reply = ActionClaimGuard.check(reply: claim, utterance: "make a folder called Work", toolSucceeded: false)
            XCTAssertTrue(reply.hasPrefix("I haven't done that yet"), "Claim not caught: \(claim)")
        }
    }

    func testHonestAndConversationalRepliesPassThrough() {
        let replies = [
            "I'll set that up if you confirm.",
            "I haven't set that up yet.",
            "Why did the bike fall over? It was two-tired.",
            "Canberra, though Sydney gets all the attention."
        ]
        for reply in replies {
            XCTAssertEqual(
                ActionClaimGuard.check(reply: reply, utterance: "tell me something", toolSucceeded: false),
                reply
            )
        }
    }

    func testStreamingGateHoldsPartialsOnceAClaimAppears() {
        final class Sink: @unchecked Sendable {
            var values: [String] = []
        }
        let sink = Sink()
        let gate = ActionClaimGuard.PartialGate { sink.values.append($0) }
        gate.push(accumulated: "Sure, here is")
        gate.push(accumulated: "Sure, here is the list")
        gate.push(accumulated: "Sure, here is the list. Reminder set for 5 PM")
        gate.push(accumulated: "Sure, here is the list. Reminder set for 5 PM. Anything else?")
        XCTAssertEqual(sink.values, ["Sure, here is", "Sure, here is the list"])
        XCTAssertTrue(gate.isHeld)
    }

    func testQuestionUtteranceRestatesAsDoThat() {
        let reply = ActionClaimGuard.check(
            reply: "I've sent it.",
            utterance: "Did you send the invoice?",
            toolSucceeded: false
        )
        XCTAssertEqual(reply, "I haven't done that yet \u{2014} want me to do that?")
    }

    // MARK: - 3. Personal data grounding (routing decision)

    func testPersonalDataQuestionsAreDetected() {
        XCTAssertEqual(PersonalDataGrounding.kind(for: "what's on my calendar today"), .calendar(window: "today"))
        XCTAssertEqual(PersonalDataGrounding.kind(for: "do I have any meetings tomorrow"), .calendar(window: "tomorrow"))
        XCTAssertEqual(PersonalDataGrounding.kind(for: "list my reminders"), .reminders)
        XCTAssertEqual(PersonalDataGrounding.kind(for: "summarize my day"), .daySummary(window: "today"))
    }

    func testWriteRequestsAndGeneralQuestionsAreNotGrounded() {
        XCTAssertNil(PersonalDataGrounding.kind(for: "remind me to call Mum"))
        XCTAssertNil(PersonalDataGrounding.kind(for: "schedule a meeting with Sam tomorrow"))
        XCTAssertNil(PersonalDataGrounding.kind(for: "what is the capital of France"))
    }

    func testDaySummaryUsesCalendarAndReminderTools() {
        let calls = PersonalDataKind.daySummary(window: "today").toolCalls.map(\.name)
        XCTAssertEqual(calls, ["list_calendar_events", "reminder"])
    }

    func testPipelineNeverInventsPersonalEntriesWhenToolsAreMissing() async {
        let registry = ToolRegistry()
        let pipeline = AssistantPipeline(
            router: DeterministicRouter(),
            toolRegistry: registry,
            policyEngine: PolicyEngine(),
            toolExecutor: ModelToolExecutor(registry: registry),
            fallbackChain: FallbackChain(pccEnabled: false, mlxEnabled: false),
            sessionManager: SessionManager(),
            referenceResolver: ContextReferenceResolver()
        )
        let resp = await pipeline.process(request: AssistantRequest(utterance: "summarize my day", origin: .cli))
        XCTAssertFalse(resp.success)
        XCTAssertEqual(resp.badge.label, "grounded")
        XCTAssertTrue(resp.responseText.contains("'list_calendar_events'"), resp.responseText)
        XCTAssertFalse(resp.responseText.lowercased().contains("meeting with"), "No invented entries")
    }

    // MARK: - 4. Current date and time

    func testNowLineIsCompactAndNamesTheZone() {
        let zone = TimeZone(identifier: "Europe/London")!
        let line = TurnGuards.nowLine(fixedNow(), timeZone: zone)
        XCTAssertTrue(line.hasPrefix("Now: "))
        XCTAssertTrue(line.contains("2026"))
        XCTAssertTrue(line.contains("Thursday"))
        XCTAssertTrue(line.hasSuffix("(\(zone.identifier))."))
    }

    func testEveryTurnContextCarriesTheNowLine() {
        let context = AssistantPipeline.assembleTurnContext(memorySection: nil, utterance: "tell me a joke", now: fixedNow())
        XCTAssertNotNil(context)
        XCTAssertTrue(context?.hasPrefix("Now: ") ?? false)
    }

    func testStaleTodayDateInToolArgumentIsCorrected() {
        let response = ModelResponse(
            content: "",
            toolCalls: [ModelToolCall(toolName: "create_calendar_event", arguments: ["start_date": "2026-03-01 17:00", "title": "Gym"])],
            providerName: "test",
            modelID: "test",
            isLocal: true
        )
        let fixed = TurnGuards.correctDates(in: response, utterance: "add gym today at 5pm", now: fixedNow())
        XCTAssertEqual(fixed.toolCalls.first?.arguments["start_date"], "2026-11-19 17:00")
        XCTAssertEqual(fixed.toolCalls.first?.arguments["title"], "Gym")
    }

    func testTomorrowPhrasingMovesDateForward() {
        let response = ModelResponse(
            content: "",
            toolCalls: [ModelToolCall(toolName: "create_calendar_event", arguments: ["start_date": "2026-03-01 09:00"])],
            providerName: "test",
            modelID: "test",
            isLocal: true
        )
        let fixed = TurnGuards.correctDates(in: response, utterance: "book it for tomorrow morning", now: fixedNow())
        XCTAssertEqual(fixed.toolCalls.first?.arguments["start_date"], "2026-11-20 09:00")
    }

    func testDatesOutsideThePastYearAreLeftAlone() {
        let response = ModelResponse(
            content: "",
            toolCalls: [ModelToolCall(toolName: "create_calendar_event", arguments: ["start_date": "2019-01-05 17:00"])],
            providerName: "test",
            modelID: "test",
            isLocal: true
        )
        let fixed = TurnGuards.correctDates(in: response, utterance: "add gym today", now: fixedNow())
        XCTAssertEqual(fixed.toolCalls.first?.arguments["start_date"], "2019-01-05 17:00")
    }

    // MARK: - 7. Instant offline refusals

    func testLiveDataRequestsGetAnInstantLocalRefusal() {
        XCTAssertNotNil(TurnGuards.offlineRefusal(for: "what's the weather like today"))
        XCTAssertNotNil(TurnGuards.offlineRefusal(for: "what's the stock price of Apple"))
        XCTAssertNotNil(TurnGuards.offlineRefusal(for: "bitcoin price right now"))
        XCTAssertNotNil(TurnGuards.offlineRefusal(for: "give me today's news"))
        XCTAssertNil(TurnGuards.offlineRefusal(for: "tell me a joke"))
    }

    func testPipelineAnswersLiveDataWithoutCallingTheModel() async {
        let registry = ToolRegistry()
        let pipeline = AssistantPipeline(
            router: DeterministicRouter(),
            toolRegistry: registry,
            policyEngine: PolicyEngine(),
            toolExecutor: ModelToolExecutor(registry: registry),
            fallbackChain: FallbackChain(pccEnabled: false, mlxEnabled: false),
            sessionManager: SessionManager(),
            referenceResolver: ContextReferenceResolver()
        )
        let resp = await pipeline.process(request: AssistantRequest(utterance: "what's the stock price of Apple", origin: .cli))
        XCTAssertEqual(resp.badge.modelID, "live-data-guard")
        XCTAssertTrue(resp.responseText.contains("live web access"))
        XCTAssertNotNil(resp.spokenText)
    }

    // MARK: - 5. Spoken text

    func testSpokenTextStripsMarkdownAndEndsWithFullStop() {
        XCTAssertEqual(TurnGuards.spokenText(for: "**Hello** there"), "Hello there.")
    }

    func testSpokenTextSmoothsListsIntoOneSentence() {
        let spoken = TurnGuards.spokenText(for: "- Alpha\n- Beta\n- Gamma\n- Delta")
        XCTAssertEqual(spoken, "Alpha, Beta and Gamma, and 1 more, shown on screen.")
    }

    func testSpokenTextIsNilForEmptyText() {
        XCTAssertNil(TurnGuards.spokenText(for: "   \n  "))
    }

    func testResponseCarriesSpokenTextSeparatelyFromResponseText() {
        let response = AssistantResponse(
            id: "1",
            success: true,
            responseText: "Short line",
            spokenText: "A full standalone sentence.",
            badge: HUDTurnBadge(label: "", provider: "test", modelID: "test", isLocal: true),
            latencyMs: 0
        )
        XCTAssertEqual(response.spokenText, "A full standalone sentence.")
        XCTAssertEqual(response.responseText, "Short line")
        let legacy = AssistantResponse(
            id: "2",
            success: true,
            responseText: "Only text",
            badge: HUDTurnBadge(label: "", provider: "test", modelID: "test", isLocal: true),
            latencyMs: 0
        )
        XCTAssertNil(legacy.spokenText, "Callers that omit spokenText fall back to responseText")
    }

    // MARK: - 6. Error phrasebook

    func testPermissionFailureNamesCalendarAndTheSettingsPath() {
        XCTAssertEqual(
            ErrorPhrasebook.phrase(for: .permissionDenied(app: "Calendar")),
            "I couldn't read Calendar \u{2014} Pearl needs Calendar access in System Settings \u{203A} Privacy & Security \u{203A} Calendars."
        )
    }

    func testPermissionErrorCodeOnCalendarToolBecomesACauseAndNextStep() {
        let result = ToolResult(success: false, message: "EventKit denied", trust: .trusted, errorCode: .permissionDenied)
        let message = ErrorPhrasebook.message(for: result, toolName: "list_calendar_events")
        XCTAssertTrue(message.hasPrefix("I couldn't read Calendar"))
        XCTAssertTrue(message.contains("Privacy & Security"))
    }

    func testPolicyDenialsAndConfirmationsKeepTheirOwnWording() {
        let denied = ToolResult(success: false, message: "Action denied by security policy: blocked", trust: .trusted, errorCode: .permissionDenied)
        XCTAssertEqual(ErrorPhrasebook.message(for: denied, toolName: "list_calendar_events"), denied.message)
        let confirm = ToolResult(success: false, message: "Confirmation required: create event", trust: .trusted, errorCode: .permissionDenied)
        XCTAssertEqual(ErrorPhrasebook.message(for: confirm, toolName: "create_calendar_event"), confirm.message)
    }

    func testTimeoutNamesToolAndSaysTimedOut() {
        let error = ModelToolExecutionError.executionTimeout(tool: "read_screen_text", seconds: 8)
        let message = ErrorPhrasebook.message(forThrown: error, toolName: "read_screen_text")
        XCTAssertTrue(message.contains("'read_screen_text'"))
        XCTAssertTrue(message.contains("timed out"))
    }

    func testAuditFailureExplainsTheRefusal() {
        let result = ToolResult(success: false, message: "Audit log unavailable \u{2014} refusing high-risk action.", trust: .trusted, errorCode: .permissionDenied)
        XCTAssertTrue(ErrorPhrasebook.message(for: result, toolName: "trash_file").contains("refused that high-risk action"))
    }

    func testAppMappingForPermissionSubjects() {
        XCTAssertEqual(ErrorPhrasebook.appName(forTool: "reminder"), "Reminders")
        XCTAssertEqual(ErrorPhrasebook.appName(forTool: "list_calendar_events"), "Calendar")
        XCTAssertNil(ErrorPhrasebook.appName(forTool: "volume"))
    }
}
