import XCTest
import Foundation
import PearlCore
@testable import PearlMemory

final class FTSQueryRetrievalTests: XCTestCase {
    var tempDirectory: URL!
    var store: MemoryStore!

    override func setUp() async throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FTSQueryTests_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        store = try MemoryStore(baseDirectory: tempDirectory)
    }

    override func tearDown() async throws {
        if let dir = tempDirectory {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    // MARK: - Query planning

    func testStopwordOnlyQueryProducesNoPlan() {
        XCTAssertNil(FTSQueryBuilder.plan(for: "tell me a one line"))
        XCTAssertNil(FTSQueryBuilder.plan(for: "what can you do, please"))
        XCTAssertNil(FTSQueryBuilder.plan(for: "   "))
        XCTAssertNil(FTSQueryBuilder.plan(for: "a an of to"))
    }

    func testShortTokensAreDropped() {
        XCTAssertEqual(FTSQueryBuilder.contentTerms(in: "go to my bo"), [])
        XCTAssertEqual(FTSQueryBuilder.contentTerms(in: "Swift"), ["swift"])
    }

    func testPlanQuotesEveryTermAndNeutralizesFTSSyntax() throws {
        let plan = try XCTUnwrap(FTSQueryBuilder.plan(for: "NEAR(dentist) * ^ \"quoted\" title:secret"))
        // Only alphanumeric terms survive, each wrapped in quotes with a prefix star.
        XCTAssertEqual(plan.terms, ["dentist", "quoted", "title", "secret"])
        XCTAssertEqual(plan.match, "\"dentist\"* OR \"quoted\"* OR \"title\"* OR \"secret\"*")
        XCTAssertFalse(plan.match.contains("("))
        XCTAssertFalse(plan.match.contains("^"))
        XCTAssertFalse(plan.match.contains(":"))
    }

    func testMinimumMatchesScalesWithContentTerms() throws {
        XCTAssertEqual(try XCTUnwrap(FTSQueryBuilder.plan(for: "dentist appointment")).minimumMatches, 1)
        XCTAssertEqual(try XCTUnwrap(FTSQueryBuilder.plan(for: "dentist appointment friday")).minimumMatches, 2)
    }

    // MARK: - Retrieval behaviour

    func testStopwordOnlyQueryReturnsNoResults() async throws {
        _ = try await store.saveItem(MemoryItem(
            category: .semantic,
            content: "Dentist appointment is on Friday at one thirty"
        ))
        let results = await store.search(query: "tell me a one line", topK: 5)
        XCTAssertTrue(results.isEmpty)
    }

    func testJokeQueryDoesNotMatchFactContainingOnlyOne() async throws {
        _ = try await store.saveItem(MemoryItem(
            category: .semantic,
            content: "Bought one new monitor stand last week"
        ))
        let results = await store.search(query: "tell me a one line joke", topK: 5)
        XCTAssertTrue(results.isEmpty, "The word 'one' is a stopword and must not drive retrieval")
    }

    func testRealQueryFindsDentistFact() async throws {
        _ = try await store.saveItem(MemoryItem(
            id: "dentist_fact",
            category: .semantic,
            content: "My dentist appointment is on Thursday at 9am"
        ))
        _ = try await store.saveItem(MemoryItem(
            id: "unrelated_fact",
            category: .semantic,
            content: "Prefers dark roast coffee in the morning"
        ))
        let results = await store.search(query: "my dentist appointment", topK: 5)
        XCTAssertEqual(results.first?.id, "dentist_fact")
        XCTAssertFalse(results.contains { $0.id == "unrelated_fact" })
    }

    func testMultiTermQueryRequiresTwoMatchesWhenThreeContentTerms() async throws {
        _ = try await store.saveItem(MemoryItem(
            id: "single_term_hit",
            category: .semantic,
            content: "Coffee machine needs descaling soon"
        ))
        _ = try await store.saveItem(MemoryItem(
            id: "two_term_hit",
            category: .semantic,
            content: "Weekend coffee plans with the team"
        ))
        let results = await store.search(query: "weekend coffee meeting", topK: 5)
        XCTAssertTrue(results.contains { $0.id == "two_term_hit" })
        XCTAssertFalse(results.contains { $0.id == "single_term_hit" })
    }

    func testFTSSpecialCharactersDoNotThrowOrInject() async throws {
        _ = try await store.saveItem(MemoryItem(
            category: .semantic,
            content: "Project budget review scheduled for Monday"
        ))
        let hostile = [
            "NEAR(budget review)",
            "budget* OR 1=1",
            "\"unbalanced quote",
            "content:secret AND budget",
            "^budget ~ review -monday",
            "budget\" OR \"review",
            "'; DROP TABLE memory_fts; --",
            "(((",
            "*** ^^^ \"\"\""
        ]
        for query in hostile {
            // Must not crash or return a SQLite error; results are simply whatever matches.
            _ = await store.search(query: query, topK: 5)
        }
        // The index is still intact after the hostile queries.
        let results = await store.search(query: "budget review", topK: 5)
        XCTAssertFalse(results.isEmpty)
    }
}
