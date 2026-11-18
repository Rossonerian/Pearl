import XCTest
@testable import PearlCore

final class LatencyTests: XCTestCase {

    // MARK: - FMSessionCache

    func testSessionCacheReusesOnlyWhenDigestMatches() {
        var cache = FMSessionCache<Int>(capacity: 4)
        cache.store(key: "s1", digest: "persona-A", value: 1)

        XCTAssertNil(cache.take(key: "s1", digest: "persona-B"), "Changed instructions must not reuse the session")
        XCTAssertTrue(cache.contains("s1"), "A digest mismatch must leave the entry in place")
        XCTAssertEqual(cache.take(key: "s1", digest: "persona-A"), 1)
    }

    func testSessionCacheTakeRemovesEntrySoConcurrentTurnsNeverShareASession() {
        var cache = FMSessionCache<Int>(capacity: 4)
        cache.store(key: "s1", digest: "d", value: 7)

        XCTAssertEqual(cache.take(key: "s1", digest: "d"), 7)
        XCTAssertNil(cache.take(key: "s1", digest: "d"), "Second take while in use must miss")
        XCTAssertFalse(cache.contains("s1"))
    }

    func testSessionCacheEvictsLeastRecentlyStoredBeyondCapacity() {
        var cache = FMSessionCache<Int>(capacity: 8)
        for i in 0..<8 {
            cache.store(key: "s\(i)", digest: "d", value: i)
        }
        XCTAssertEqual(cache.count, 8)

        // Refreshing s0 makes s1 the oldest entry.
        cache.store(key: "s0", digest: "d", value: 100)
        cache.store(key: "s8", digest: "d", value: 8)

        XCTAssertEqual(cache.count, 8, "Cache must never exceed its capacity")
        XCTAssertFalse(cache.contains("s1"), "Least recently stored entry should be evicted")
        XCTAssertTrue(cache.contains("s0"))
        XCTAssertTrue(cache.contains("s8"))
    }

    func testSessionCacheRemoveAndMinimumCapacity() {
        var cache = FMSessionCache<Int>(capacity: 0)
        XCTAssertEqual(cache.capacity, 1, "Capacity is clamped to at least one entry")

        cache.store(key: "a", digest: "d", value: 1)
        cache.store(key: "b", digest: "d", value: 2)
        XCTAssertEqual(cache.count, 1)
        XCTAssertTrue(cache.contains("b"))

        cache.remove(key: "b")
        XCTAssertEqual(cache.count, 0)
    }

    // MARK: - Tool relevance pre-check

    private var sampleTools: [FMToolEntry] {
        AppleFMProvider.fallbackToolSignatures.map { FMToolEntry(signature: $0) }
    }

    func testToolEntryParsesNameAndArgumentKeywords() {
        let entry = FMToolEntry(signature: "create_directory(path*, recursive, create_if_missing)")
        XCTAssertEqual(entry.name, "create_directory")
        XCTAssertEqual(entry.signature, "create_directory(path*, recursive, create_if_missing)")
        XCTAssertTrue(entry.tokens.contains("folder"), "'directory' is a synonym for 'folder'")
        XCTAssertTrue(entry.tokens.contains("path"))
        XCTAssertFalse(entry.tokens.contains("*"))
    }

    func testNoToolKeywordsMeansNoIntentPass() {
        let conversational = "tell me a joke about cats and explain photosynthesis"
        XCTAssertTrue(FMToolRelevance.topTools(for: conversational, in: sampleTools, limit: 8).isEmpty)
    }

    func testRelevantUtteranceSelectsMatchingTool() {
        let picked = FMToolRelevance.topTools(for: "what is my battery at", in: sampleTools, limit: 8)
        XCTAssertEqual(picked.first?.name, "battery")
    }

    func testSynonymsMapSpokenWordsToTools() {
        let picked = FMToolRelevance.topTools(for: "mute the sound", in: sampleTools, limit: 8)
        XCTAssertTrue(picked.contains { $0.name == "volume" })

        let trash = FMToolRelevance.topTools(for: "delete that file", in: sampleTools, limit: 8)
        XCTAssertTrue(trash.contains { $0.name == "trash_file" })
    }

    func testToolCandidateListIsCappedAndOrderedByScore() {
        let utterance = "open close trash move rename copy file folder directory path"
        let picked = FMToolRelevance.topTools(for: utterance, in: sampleTools, limit: 3)
        XCTAssertLessThanOrEqual(picked.count, 3)
        XCTAssertEqual(FMToolRelevance.topTools(for: utterance, in: sampleTools, limit: 0).count, 0)

        // Scores must be non-increasing across the returned list.
        let query = FMToolRelevance.tokenize(utterance)
        let scores = FMToolRelevance.topTools(for: utterance, in: sampleTools, limit: 8).map {
            query.intersection($0.tokens).count
        }
        XCTAssertEqual(scores, scores.sorted(by: >))
    }

    func testIntentInstructionsListOnlyCandidates() {
        let candidates = Array(sampleTools.prefix(2))
        let instructions = AppleFMProvider.intentInstructions(for: candidates)
        XCTAssertTrue(instructions.contains(candidates[0].signature))
        XCTAssertTrue(instructions.contains(candidates[1].signature))
        XCTAssertFalse(instructions.contains(sampleTools[5].signature))
    }

    // MARK: - Timeout

    func testTimeoutFailsSlowOperationWithClearError() async {
        do {
            _ = try await fmWithTimeout(seconds: 0.05) { () async throws -> Int in
                try await Task.sleep(nanoseconds: 3_000_000_000)
                return 1
            }
            XCTFail("Slow operation should time out")
        } catch let error as AppleFMError {
            guard case .timedOut(let seconds) = error else {
                return XCTFail("Expected timedOut, got \(error)")
            }
            XCTAssertEqual(seconds, 0.05, accuracy: 0.0001)
            XCTAssertTrue(error.localizedDescription.contains("On-device model timed out"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testTimeoutReturnsFastResult() async throws {
        let value = try await fmWithTimeout(seconds: 5) { () async throws -> Int in 42 }
        XCTAssertEqual(value, 42)
    }

    func testTimeoutPropagatesOperationError() async {
        struct Boom: Error {}
        do {
            _ = try await fmWithTimeout(seconds: 5) { () async throws -> Int in throw Boom() }
            XCTFail("Operation error should propagate")
        } catch is Boom {
            // expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - Context defaults

    func testExecutionContextDefaultsKeepExistingCallersWorking() {
        let context = ModelExecutionContext(systemPrompt: "x")
        XCTAssertNil(context.sessionID)
        XCTAssertNil(context.onPartial)
        XCTAssertNil(context.turnContext)
        XCTAssertFalse(context.forceEscalation)
    }

    // MARK: - Session reuse across turns

    func testSameStableInstructionsReuseSessionDespiteDifferentMemoryContext() {
        let stable = "You are Pearl. Be brief."
        let turnOne = ModelExecutionContext(systemPrompt: stable, sessionID: "conv-1", turnContext: "- likes tea")
        let turnTwo = ModelExecutionContext(systemPrompt: stable, sessionID: "conv-1", turnContext: "- lives in Oslo")

        // The digest ignores per-turn memory, so the second turn matches the first turn's cache entry.
        let digestOne = AppleFMProvider.sessionDigest(for: turnOne)
        let digestTwo = AppleFMProvider.sessionDigest(for: turnTwo)
        XCTAssertEqual(digestOne, digestTwo)

        var cache = FMSessionCache<Int>(capacity: 4)
        cache.store(key: "conv-1", digest: digestOne, value: 1)
        XCTAssertEqual(cache.take(key: "conv-1", digest: digestTwo), 1, "Turn two should reuse the cached session")
    }

    func testMemoryContextIsPrependedToPromptAndCapped() {
        let composed = AppleFMProvider.composeTurnPrompt("what do I like?", turnContext: "- likes tea")
        XCTAssertEqual(composed, "Context:\n- likes tea\n\nUser: what do I like?")

        XCTAssertEqual(AppleFMProvider.composeTurnPrompt("hi", turnContext: nil), "hi")
        XCTAssertEqual(AppleFMProvider.composeTurnPrompt("hi", turnContext: "  \n "), "hi")

        let huge = String(repeating: "m", count: AppleFMProvider.turnContextCharLimit + 500)
        let capped = AppleFMProvider.composeTurnPrompt("q", turnContext: huge)
        XCTAssertEqual(capped.count, "Context:\n".count + AppleFMProvider.turnContextCharLimit + "\n\nUser: q".count)
    }
}
