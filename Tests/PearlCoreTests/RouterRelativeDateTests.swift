import XCTest
@testable import PearlCore

/// RelativeDateResolver and DurationPhrase with a fixed clock: Thursday 19 November 2026, 10:00 in New York.
final class RouterRelativeDateTests: XCTestCase {

    private var calendar: Calendar!
    private var resolver: RelativeDateResolver!

    override func setUp() {
        super.setUp()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        cal.firstWeekday = 2
        calendar = cal
        resolver = RelativeDateResolver(now: date(2026, 11, 19, 10, 0), calendar: cal)
    }

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
        var components = DateComponents()
        components.year = y
        components.month = m
        components.day = d
        components.hour = h
        components.minute = min
        return calendar.date(from: components)!
    }

    private func string(_ value: Date?) -> String? {
        value.map { RelativeDateResolver.toolString($0, calendar: calendar) }
    }

    // MARK: - Windows

    func testDayWindowsAreWholeCalendarDays() {
        let today = resolver.window(for: "today")
        XCTAssertEqual(today?.start, date(2026, 11, 19))
        XCTAssertEqual(today?.end, date(2026, 11, 20))
        XCTAssertEqual(today?.label, "today")

        XCTAssertEqual(resolver.window(for: "tomorrow")?.start, date(2026, 11, 20))
        XCTAssertEqual(resolver.window(for: "tomorrow")?.end, date(2026, 11, 21))
        XCTAssertEqual(resolver.window(for: "yesterday")?.end, date(2026, 11, 19))
    }

    func testWeekWindows() {
        let thisWeek = resolver.window(for: "this week")
        XCTAssertEqual(thisWeek?.start, date(2026, 11, 19))
        XCTAssertEqual(thisWeek?.end, date(2026, 11, 23), "Monday-first week ends Sunday night")

        let nextWeek = resolver.window(for: "next week")
        XCTAssertEqual(nextWeek?.start, date(2026, 11, 23))
        XCTAssertEqual(nextWeek?.end, date(2026, 11, 30))
    }

    func testPartsOfDay() {
        XCTAssertEqual(resolver.window(for: "this afternoon")?.start, date(2026, 11, 19, 12))
        XCTAssertEqual(resolver.window(for: "this afternoon")?.end, date(2026, 11, 19, 17))
        XCTAssertEqual(resolver.window(for: "this morning")?.end, date(2026, 11, 19, 12))
        XCTAssertEqual(resolver.window(for: "tonight")?.start, date(2026, 11, 19, 18))
    }

    func testNextNDays() {
        let window = resolver.window(for: "next 3 days")
        XCTAssertEqual(window?.start, date(2026, 11, 19))
        XCTAssertEqual(window?.end, date(2026, 11, 22))
        XCTAssertEqual(resolver.window(for: "seven days")?.end, date(2026, 11, 26))
    }

    func testWeekdayNames() {
        XCTAssertEqual(resolver.window(for: "friday")?.start, date(2026, 11, 20), "Friday is the next day from Thursday")
        XCTAssertEqual(resolver.window(for: "thursday")?.start, date(2026, 11, 19), "Today counts for the bare weekday")
        XCTAssertEqual(resolver.window(for: "next thursday")?.start, date(2026, 11, 26), "'next' skips today")
        XCTAssertEqual(resolver.window(for: "monday")?.start, date(2026, 11, 23))
    }

    func testExplicitDates() {
        XCTAssertEqual(resolver.window(for: "dec 3")?.start, date(2026, 12, 3))
        XCTAssertEqual(resolver.window(for: "December 3rd")?.start, date(2026, 12, 3))
        XCTAssertEqual(resolver.window(for: "2027-01-15")?.start, date(2027, 1, 15))
        XCTAssertEqual(resolver.window(for: "12/24")?.start, date(2026, 12, 24))
    }

    func testUnknownPhrasesDoNotResolve() {
        XCTAssertNil(resolver.window(for: "sometime soon"))
        XCTAssertNil(resolver.window(for: "in march"))
        XCTAssertNil(resolver.window(for: ""))
    }

    // MARK: - Instants

    func testRelativeInstants() {
        XCTAssertEqual(resolver.date(for: "in 2 hours"), date(2026, 11, 19, 12))
        XCTAssertEqual(resolver.date(for: "in 10 minutes"), date(2026, 11, 19, 10, 10))
    }

    func testDayWithTime() {
        XCTAssertEqual(string(resolver.date(for: "tomorrow at 5pm")), "2026-11-20 17:00")
        XCTAssertEqual(string(resolver.date(for: "friday 9am")), "2026-11-20 09:00")
        XCTAssertEqual(string(resolver.date(for: "tomorrow at 9")), "2026-11-20 09:00")
        XCTAssertEqual(string(resolver.date(for: "tonight at 8")), "2026-11-19 20:00")
        XCTAssertEqual(string(resolver.date(for: "5:30 pm")), "2026-11-19 17:30")
        XCTAssertEqual(string(resolver.date(for: "noon")), "2026-11-19 12:00")
        XCTAssertEqual(string(resolver.date(for: "2026-12-01 14:00")), "2026-12-01 14:00")
    }

    func testBareDayUsesNineAM() {
        XCTAssertEqual(string(resolver.date(for: "tomorrow")), "2026-11-20 09:00")
    }

    func testAmbiguousBareNumberDoesNotResolve() {
        XCTAssertNil(resolver.date(for: "10"))
        XCTAssertNil(resolver.date(for: "now"))
    }

    // MARK: - Splitting a due phrase from a reminder title

    func testSplitDueDateFromTitle() {
        let split = resolver.splitDueDate(from: "call mom tomorrow at 5pm")
        XCTAssertEqual(split?.title, "call mom")
        XCTAssertEqual(string(split?.due), "2026-11-20 17:00")

        let onDay = resolver.splitDueDate(from: "pay rent on friday")
        XCTAssertEqual(onDay?.title, "pay rent")
        XCTAssertEqual(string(onDay?.due), "2026-11-20 09:00")
    }

    func testNoDueDateLeavesTitleAlone() {
        XCTAssertNil(resolver.splitDueDate(from: "team standup at 10"))
        XCTAssertNil(resolver.splitDueDate(from: "buy milk"))
    }

    // MARK: - Durations

    func testDurationParsing() {
        XCTAssertEqual(DurationPhrase.parse("1 minute"), 60)
        XCTAssertEqual(DurationPhrase.parse("90 seconds"), 90)
        XCTAssertEqual(DurationPhrase.parse("1h 30m"), 5400)
        XCTAssertEqual(DurationPhrase.parse("1h30m"), 5400)
        XCTAssertEqual(DurationPhrase.parse("2 hours"), 7200)
        XCTAssertEqual(DurationPhrase.parse("1.5 hours"), 5400)
        XCTAssertEqual(DurationPhrase.parse("fifteen minutes"), 900)
        XCTAssertEqual(DurationPhrase.parse("a minute"), 60)
        XCTAssertEqual(DurationPhrase.parse("half an hour"), 1800)
        XCTAssertNil(DurationPhrase.parse("pasta"))
        XCTAssertNil(DurationPhrase.parse(""))
    }

    func testDurationExtractionKeepsLabel() {
        let extraction = DurationPhrase.extract("for pasta 5 minutes")
        XCTAssertEqual(extraction?.seconds, 300)
        XCTAssertEqual(extraction?.remainder, "for pasta")
    }

    func testDurationDescriptions() {
        XCTAssertEqual(DurationPhrase.describe(seconds: 90), "1 minute 30 seconds")
        XCTAssertEqual(DurationPhrase.describe(seconds: 5400), "1 hour 30 minutes")
        XCTAssertEqual(DurationPhrase.describe(seconds: 1), "1 second")
        XCTAssertEqual(DurationPhrase.describe(seconds: 0), "0 seconds")
    }
}
