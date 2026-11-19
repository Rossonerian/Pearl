import XCTest
@testable import PearlCore

/// Phrase routing for timers, reminders, calendar ranges, disk/system facts, weather and capability questions.
/// The clock is fixed to Thursday 19 November 2026, 10:00, in a Monday-first calendar, so every date is exact.
final class RouterIntentPhraseTests: XCTestCase {

    private var router: DeterministicRouter!

    override func setUp() {
        super.setUp()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        calendar.firstWeekday = 2
        let fixed = fixedNow(calendar: calendar)
        router = DeterministicRouter(clock: { fixed }, calendar: calendar)
    }

    override func tearDown() {
        router = nil
        super.tearDown()
    }

    private func expectTool(_ utterance: String, _ tool: String, file: StaticString = #filePath, line: UInt = #line) -> ResolvedIntent? {
        guard let result = router.resolve(utterance: utterance) else {
            XCTFail("Expected '\(tool)' for '\(utterance)' but got nil", file: file, line: line)
            return nil
        }
        XCTAssertEqual(result.toolName, tool, "Wrong tool for '\(utterance)'", file: file, line: line)
        return result
    }

    private func expectNotTool(_ utterance: String, _ tool: String, file: StaticString = #filePath, line: UInt = #line) {
        let result = router.resolve(utterance: utterance)
        XCTAssertNotEqual(result?.toolName, tool, "'\(utterance)' must not route to '\(tool)'", file: file, line: line)
    }

    // MARK: - Timers

    func testTimerSetPhrasesCarryDurationInSeconds() {
        let cases: [(String, String)] = [
            ("set a timer for 1 minute", "60"),
            ("set a timer for 90 seconds", "90"),
            ("start a 10 minute timer", "600"),
            ("set a timer for 1h 30m", "5400"),
            ("set a timer for one hour and thirty minutes", "5400"),
            ("set a timer for half an hour", "1800"),
            ("create a 2 minute timer", "120")
        ]
        for (utterance, seconds) in cases {
            let result = expectTool(utterance, "timer")
            XCTAssertEqual(result?.arguments["action"], "set", "'\(utterance)'")
            XCTAssertEqual(result?.arguments["duration"], seconds, "'\(utterance)'")
        }
    }

    func testTimerLabelsAreExtracted() {
        let pasta = expectTool("set a timer for 5 minutes for pasta", "timer")
        XCTAssertEqual(pasta?.arguments["duration"], "300")
        XCTAssertEqual(pasta?.arguments["label"], "pasta")

        let tea = expectTool("timer for 2 minutes called tea", "timer")
        XCTAssertEqual(tea?.arguments["label"], "tea")
        XCTAssertEqual(tea?.arguments["duration"], "120")
    }

    func testTimerWithoutDurationAsksViaEmptyDuration() {
        let result = expectTool("set a timer", "timer")
        XCTAssertEqual(result?.arguments["action"], "set")
        XCTAssertEqual(result?.arguments["duration"], "")
    }

    func testTimerCancelPhrases() {
        let mine = expectTool("cancel my timer", "timer")
        XCTAssertEqual(mine?.arguments["action"], "cancel")
        XCTAssertEqual(mine?.arguments["all"], "false")

        let all = expectTool("cancel all timers", "timer")
        XCTAssertEqual(all?.arguments["all"], "true")

        let labelled = expectTool("delete the pasta timer", "timer")
        XCTAssertEqual(labelled?.arguments["action"], "cancel")
        XCTAssertEqual(labelled?.arguments["label"], "pasta")

        let stop = expectTool("stop the timer", "timer")
        XCTAssertEqual(stop?.arguments["action"], "cancel")
    }

    func testTimeLeftAndListPhrases() {
        for utterance in ["how much time is left on my timer", "what timers do I have", "list my timers", "check my timer"] {
            let result = expectTool(utterance, "timer")
            XCTAssertEqual(result?.arguments["action"], "list", "'\(utterance)'")
        }
    }

    // MARK: - Reminders

    func testReminderListAndDueWindows() {
        for utterance in ["what reminders do I have", "show my reminders", "list my reminders", "my reminders"] {
            let result = expectTool(utterance, "reminder")
            XCTAssertEqual(result?.arguments["action"], "list", "'\(utterance)'")
            XCTAssertNil(result?.arguments["window"], "'\(utterance)' should not filter by window")
        }

        let due = expectTool("what's due today", "reminder")
        XCTAssertEqual(due?.arguments["action"], "list")
        XCTAssertEqual(due?.arguments["window"], "today")

        let tomorrow = expectTool("what reminders are due tomorrow", "reminder")
        XCTAssertEqual(tomorrow?.arguments["window"], "tomorrow")
    }

    func testBareRemindMeAsksWhatToRemind() {
        let result = expectTool("remind me", "reminder")
        XCTAssertEqual(result?.arguments["action"], "create")
        XCTAssertEqual(result?.arguments["title"], "")
    }

    func testReminderWithDueDateSplitsTitleAndTime() {
        let tomorrow = expectTool("remind me to call mom tomorrow at 5pm", "reminder")
        XCTAssertEqual(tomorrow?.arguments["title"], "call mom")
        XCTAssertEqual(tomorrow?.arguments["due"], "2026-11-20 17:00")

        let relative = expectTool("remind me in 10 minutes to stretch", "reminder")
        XCTAssertEqual(relative?.arguments["title"], "stretch")
        XCTAssertEqual(relative?.arguments["due"], "2026-11-19 10:10")

        let weekday = expectTool("remind me to pay rent on friday", "reminder")
        XCTAssertEqual(weekday?.arguments["title"], "pay rent")
        XCTAssertEqual(weekday?.arguments["due"], "2026-11-20 09:00")
    }

    func testReminderWithoutDueDateKeepsFullTitle() {
        let result = expectTool("add reminder team standup at 10", "reminder")
        XCTAssertEqual(result?.arguments["title"], "team standup at 10")
        XCTAssertNil(result?.arguments["due"])
    }

    func testCompleteReminder() {
        let result = expectTool("complete reminder buy milk", "reminder")
        XCTAssertEqual(result?.arguments["action"], "complete")
        XCTAssertEqual(result?.arguments["title"], "buy milk")
    }

    // MARK: - Calendar

    func testCalendarQueriesResolveRanges() {
        let today = expectTool("what's on my calendar today", "list_calendar_events")
        XCTAssertEqual(today?.arguments["time_window"], "today")
        XCTAssertEqual(today?.arguments["start_date"], "2026-11-19 00:00")
        XCTAssertEqual(today?.arguments["end_date"], "2026-11-20 00:00")

        let tomorrow = expectTool("what's on my calendar tomorrow", "list_calendar_events")
        XCTAssertEqual(tomorrow?.arguments["start_date"], "2026-11-20 00:00")
        XCTAssertEqual(tomorrow?.arguments["end_date"], "2026-11-21 00:00")

        let week = expectTool("what's on my calendar this week", "list_calendar_events")
        XCTAssertEqual(week?.arguments["start_date"], "2026-11-19 00:00")
        XCTAssertEqual(week?.arguments["end_date"], "2026-11-23 00:00")
    }

    func testCalendarSynonymsAndWeekdays() {
        XCTAssertEqual(expectTool("meetings today", "list_calendar_events")?.arguments["time_window"], "today")
        XCTAssertEqual(expectTool("my schedule tomorrow", "list_calendar_events")?.arguments["time_window"], "tomorrow")
        let friday = expectTool("do I have any meetings friday", "list_calendar_events")
        XCTAssertEqual(friday?.arguments["start_date"], "2026-11-20 00:00")
    }

    // MARK: - Disk and system

    func testDiskAndSystemPhrases() {
        for utterance in ["how much disk space is left", "how much storage is left on my mac", "how much free space do I have"] {
            XCTAssertEqual(expectTool(utterance, "disk_space")?.toolName, "disk_space", "'\(utterance)'")
        }
        for utterance in ["what chip is in my Mac", "how much RAM do I have", "what version of macOS am I on", "how long has my mac been on", "system info"] {
            XCTAssertEqual(expectTool(utterance, "system_info")?.toolName, "system_info", "'\(utterance)'")
        }
    }

    // MARK: - Weather

    func testWeatherOffersWeatherAppInsteadOfGuessing() {
        XCTAssertEqual(expectTool("what's the weather", "weather")?.toolName, "weather")
        XCTAssertEqual(expectTool("will it rain tomorrow", "weather")?.toolName, "weather")
        let open = expectTool("open weather", "open_app")
        XCTAssertEqual(open?.arguments["app"], "weather")
    }

    // MARK: - Capability

    func testCapabilityQuestions() {
        for utterance in ["what can you do", "what can you do?", "help", "Help me", "what can you help me with"] {
            XCTAssertEqual(expectTool(utterance, "pearl_capabilities")?.toolName, "pearl_capabilities", "'\(utterance)'")
        }
    }

    // MARK: - Negatives: these must not route to the new tools

    func testNegativesDoNotRouteToNewTools() {
        expectNotTool("remind me to set a timer", "timer")
        expectNotTool("set a reminder for the dentist", "timer")
        expectNotTool("what time is it", "timer")
        expectNotTool("set volume to 40", "timer")
        expectNotTool("set volume to 40", "reminder")
        expectNotTool("what's on my screen", "list_calendar_events")
        expectNotTool("what's on my calendar in March", "list_calendar_events")
        expectNotTool("help me write an email to my landlord", "pearl_capabilities")
        expectNotTool("how much space does this file take", "disk_space")
        expectNotTool("can you open Safari", "pearl_capabilities")
        expectNotTool("what is the capital of france", "pearl_capabilities")
        expectNotTool("tell me a joke about timers", "timer")
        expectNotTool("what's due in March", "reminder")
    }

    func testTimeQuestionStillUsesClock() {
        XCTAssertEqual(expectTool("what time is it", "local_time")?.toolName, "local_time")
        XCTAssertEqual(expectTool("battery", "battery")?.toolName, "battery")
    }

    func testNegatedTimerRequestsDoNotExecute() {
        XCTAssertNil(router.resolve(utterance: "don't set a timer for 1 minute"))
        XCTAssertNil(router.resolve(utterance: "never mind the timer"))
    }

    func testBareRemindMeWithoutAnyWordsIsNotAList() {
        XCTAssertNotEqual(router.resolve(utterance: "remind me")?.arguments["action"], "list")
    }
}

/// 2026-11-19 10:00 in the given calendar, the fixed "now" for router tests.
private func fixedNow(calendar: Calendar) -> Date {
    var components = DateComponents()
    components.year = 2026
    components.month = 11
    components.day = 19
    components.hour = 10
    components.minute = 0
    return calendar.date(from: components)!
}
