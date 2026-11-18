import XCTest
@testable import PearlCore

final class LocalTimeAnswerTests: XCTestCase {

    private let router = DeterministicRouter()
    // 2026-11-18 15:42 UTC, a Wednesday.
    private let fixedNow = ISO8601DateFormatter().date(from: "2026-11-18T15:42:00Z")!
    private let utc = TimeZone(identifier: "UTC")!

    func testClockQuestionsResolveToDeterministicLocalTimeIntent() {
        for utterance in ["what time is it?", "What's the time", "what time is it now", "what's the date today?", "what day is it?"] {
            let intent = router.resolve(utterance: utterance)
            XCTAssertEqual(intent?.toolName, "local_time", "'\(utterance)' should not reach a model")
            XCTAssertEqual(intent?.confidence, 1.0)
        }
        XCTAssertEqual(router.resolve(utterance: "what time is it?")?.arguments["kind"], "time")
        XCTAssertEqual(router.resolve(utterance: "what's the date today?")?.arguments["kind"], "date")
    }

    func testCityQuestionsCarryTheCityArgument() {
        let intent = router.resolve(utterance: "what time is it in Tokyo?")
        XCTAssertEqual(intent?.toolName, "local_time")
        XCTAssertEqual(intent?.arguments["city"], "tokyo")
    }

    func testUnrelatedTimeMentionsAreNotClockQuestions() {
        XCTAssertNil(LocalTimeAnswer.match("what is the time complexity of quicksort"))
        XCTAssertNil(LocalTimeAnswer.match("set a reminder at time five"))
        XCTAssertNil(LocalTimeAnswer.match("how long until the time machine finishes"))
        XCTAssertNotEqual(router.resolve(utterance: "remind me at time five")?.toolName, "local_time")
    }

    func testLocalReplyUsesInjectedClock() {
        let reply = LocalTimeAnswer.reply(arguments: ["kind": "time"], now: fixedNow, localZone: utc)
        XCTAssertEqual(reply, "It's 3:42 PM here (GMT).")
    }

    func testCityReplyConvertsToTheCityZone() {
        let time = LocalTimeAnswer.reply(arguments: ["kind": "time", "city": "tokyo"], now: fixedNow, localZone: utc)
        XCTAssertEqual(time, "It's 12:42 AM in Tokyo (GMT+9).")

        let date = LocalTimeAnswer.reply(arguments: ["kind": "date", "city": "tokyo"], now: fixedNow, localZone: utc)
        XCTAssertEqual(date, "In Tokyo it's Thursday, 19 November 2026.")
    }

    func testDateReplyNamesTheDay() {
        let reply = LocalTimeAnswer.reply(arguments: ["kind": "date"], now: fixedNow, localZone: utc)
        XCTAssertEqual(reply, "Today is Wednesday, 18 November 2026.")
    }

    func testLocalTimeIsResolvedByRouterButIsNotARegisteredTool() {
        // Plan steps must skip local_time (it is answered inline, not executed as a tool).
        XCTAssertEqual(router.resolve(utterance: "what time is it")?.toolName, "local_time")
        XCTAssertNil(CentralToolCatalog.shared.tool(named: "local_time"))
        XCTAssertNil(ToolRegistry.shared.tool(named: "local_time"))
    }

    func testUnknownCityIsAnsweredHonestlyWithLocalTime() {
        let reply = LocalTimeAnswer.reply(arguments: ["kind": "time", "city": "Atlantis"], now: fixedNow, localZone: utc)
        XCTAssertTrue(reply.hasPrefix("I don't have a time zone for Atlantis yet."))
        XCTAssertTrue(reply.contains("3:42 PM here"))
    }
}
