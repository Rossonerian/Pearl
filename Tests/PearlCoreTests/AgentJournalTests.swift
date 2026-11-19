import XCTest
@testable import PearlCore

final class AgentJournalTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("AgentJournalTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testSaveLoadAndListUnfinished() async throws {
        let journal = try AgentJournal(directory: dir)
        let running = AgentRunRecord(goal: "running goal", plan: ["a", "b"], state: .acting, startedAt: Date(timeIntervalSinceNow: -60))
        let finished = AgentRunRecord(goal: "finished goal", state: .done, summary: "all good")
        try await journal.save(running)
        try await journal.save(finished)

        let unfinished = try await journal.loadUnfinished()
        XCTAssertEqual(unfinished.map(\.id), [running.id], "only unfinished runs are listed")
        XCTAssertEqual(unfinished.first?.plan, ["a", "b"])

        let loaded = try await journal.load(id: finished.id)
        XCTAssertEqual(loaded?.summary, "all good")
        let missing = try await journal.load(id: UUID())
        XCTAssertNil(missing)
    }

    func testMarkFinishedRemovesRunFromUnfinished() async throws {
        let journal = try AgentJournal(directory: dir)
        let run = AgentRunRecord(goal: "to finish", state: .waitingForUser)
        try await journal.save(run)

        try await journal.markFinished(id: run.id, state: .stopped, summary: "dismissed by user")

        let unfinished = try await journal.loadUnfinished()
        XCTAssertTrue(unfinished.isEmpty)
        let loaded = try await journal.load(id: run.id)
        XCTAssertEqual(loaded?.state, .stopped)
        XCTAssertEqual(loaded?.summary, "dismissed by user")
    }

    func testMarkFinishedUnknownRunThrows() async throws {
        let journal = try AgentJournal(directory: dir)
        do {
            try await journal.markFinished(id: UUID(), state: .failed, summary: "")
            XCTFail("expected runNotFound")
        } catch AgentJournalError.runNotFound {
            // expected
        }
    }

    func testUnfinishedRunsSurviveReopeningTheJournal() async throws {
        let run = AgentRunRecord(goal: "survives restart", plan: ["step"], state: .paused)
        do {
            let journal = try AgentJournal(directory: dir)
            try await journal.save(run)
        }
        // A new journal over the same directory simulates an app restart.
        let reopened = try AgentJournal(directory: dir)
        let unfinished = try await reopened.loadUnfinished()
        XCTAssertEqual(unfinished.count, 1)
        XCTAssertEqual(unfinished.first?.goal, "survives restart")
        XCTAssertEqual(unfinished.first?.state, .paused)
    }

    func testUnreadableFilesAreSkipped() async throws {
        let journal = try AgentJournal(directory: dir)
        try await journal.save(AgentRunRecord(goal: "good", state: .acting))
        try "not json".write(to: dir.appendingPathComponent("broken.json"), atomically: true, encoding: .utf8)

        let unfinished = try await journal.loadUnfinished()
        XCTAssertEqual(unfinished.map(\.goal), ["good"])
    }
}
