import XCTest
@testable import PearlCore
@testable import PearlTools

/// Reminder due dates, due-window listing, and the clarifying reply for empty requests.
/// Every test uses an isolated local store, so EventKit (real Reminders) is never touched.
final class ReminderDueDateToolTests: XCTestCase {

    private var directory: URL!
    private var tool: ReminderTool!
    private let context = ToolExecutionContext(trustState: .trusted)

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ReminderDueDateTests-\(UUID().uuidString)", isDirectory: true)
        tool = ReminderTool(localStoreURL: directory.appendingPathComponent("reminders.json"))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func futureString(daysAhead: Int, hour: Int = 9) -> String {
        let calendar = Calendar.current
        let day = calendar.date(byAdding: .day, value: daysAhead, to: Date())!
        var components = calendar.dateComponents([.year, .month, .day], from: day)
        components.hour = hour
        components.minute = 0
        let date = calendar.date(from: components)!
        return RelativeDateResolver.toolString(date, calendar: calendar)
    }

    func testEmptyCreateAsksWhatToRemind() async throws {
        let result = try await tool.execute(args: ["action": "create"], context: context)
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.message, "What should I remind you about?")
        XCTAssertNil(result.undoAction)
    }

    func testNoArgumentsAsksInsteadOfListing() async throws {
        let result = try await tool.execute(args: [:], context: context)
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.message, "What should I remind you about?")
    }

    func testPastDueDateIsNotCreatedAndSuggestsAFutureTime() async throws {
        let result = try await tool.execute(args: ["action": "create", "title": "call mom", "due": "2001-01-01 09:00"], context: context)
        XCTAssertFalse(result.success)
        XCTAssertTrue(result.message.contains("has already passed"), result.message)
        XCTAssertTrue(result.message.contains("Did you mean"), result.message)

        let list = try await tool.execute(args: ["action": "list"], context: context)
        XCTAssertFalse(list.message.contains("call mom"), "A rejected reminder must not be stored")
    }

    func testFutureDueDateIsStoredAndShownInTheList() async throws {
        let due = futureString(daysAhead: 30, hour: 17)
        let created = try await tool.execute(args: ["action": "create", "title": "renew passport", "due": due], context: context)
        XCTAssertTrue(created.success, created.message)
        XCTAssertTrue(created.message.contains("due"), created.message)

        let list = try await tool.execute(args: ["action": "list"], context: context)
        XCTAssertTrue(list.message.contains("renew passport (due "), list.message)
    }

    func testListWindowKeepsOnlyRemindersDueInThatWindow() async throws {
        _ = try await tool.execute(args: ["action": "create", "title": "later", "due": futureString(daysAhead: 40)], context: context)
        _ = try await tool.execute(args: ["action": "create", "title": "undated"], context: context)

        let todayList = try await tool.execute(args: ["action": "list", "window": "today"], context: context)
        XCTAssertTrue(todayList.message.contains("No active reminders due today"), todayList.message)
        XCTAssertFalse(todayList.message.contains("undated"), "Undated reminders are not due today")
        XCTAssertFalse(todayList.message.contains("later"))
    }

    func testUnreadableWindowIsAnError() async throws {
        let result = try await tool.execute(args: ["action": "list", "window": "sometime in the spring"], context: context)
        XCTAssertFalse(result.success)
    }

    func testLegacyStoreWithoutDueDateStillDecodes() throws {
        let url = directory.appendingPathComponent("legacy.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(["old reminder"]).write(to: url)
        let legacy = ReminderTool(localStoreURL: url)
        let list = expectation(description: "list")
        Task {
            let result = try await legacy.execute(args: ["action": "list"], context: self.context)
            XCTAssertTrue(result.message.contains("old reminder"), result.message)
            list.fulfill()
        }
        wait(for: [list], timeout: 5)
    }
}
