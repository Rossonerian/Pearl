import XCTest
@testable import PearlCore

final class SpendCapTrackerTests: XCTestCase {
    var tracker: SpendCapTracker!
    
    override func setUp() {
        super.setUp()
        tracker = SpendCapTracker(monthlyCapUSD: 10.0, maxTokensPerTurn: 4096)
        tracker.resetForTesting(initialSpend: 0.0)
    }
    
    override func tearDown() {
        tracker.resetForTesting(initialSpend: 0.0)
        tracker = nil
        super.tearDown()
    }
    
    // MARK: - Turn Token Limit Checks
    
    func testTurnTokenLimitWithinThreshold() {
        XCTAssertNoThrow(try tracker.checkTurnTokenLimit(tokens: 100))
        XCTAssertNoThrow(try tracker.checkTurnTokenLimit(tokens: 4096))
    }
    
    func testTurnTokenLimitExceeded() {
        XCTAssertThrowsError(try tracker.checkTurnTokenLimit(tokens: 4097)) { error in
            guard let spendError = error as? SpendCapError else {
                return XCTFail("Expected SpendCapError, got \(error)")
            }
            if case .exceededPerTurnTokenCap(let requested, let max) = spendError {
                XCTAssertEqual(requested, 4097)
                XCTAssertEqual(max, 4096)
                XCTAssertTrue(spendError.localizedDescription.contains("Requested tokens (4097) exceeds maximum"))
            } else {
                XCTFail("Expected exceededPerTurnTokenCap, got \(spendError)")
            }
        }
    }
    
    // MARK: - Monthly Spend Cap Enforcement
    
    func testSpendCapInitialState() {
        XCTAssertEqual(tracker.currentSpend(), 0.0, accuracy: 0.0001)
        XCTAssertNoThrow(try tracker.checkSpendCap())
    }
    
    func testRecordUsageIncrementsSpend() {
        // Claude Haiku: $0.80 / MTok in, $4.00 / MTok out
        // 100,000 input = 0.08 USD, 50,000 output = 0.20 USD -> 0.28 USD
        let cost = tracker.recordUsage(modelID: "claude-3-5-haiku", inputTokens: 100_000, outputTokens: 50_000)
        XCTAssertEqual(cost, 0.28, accuracy: 0.001)
        XCTAssertEqual(tracker.currentSpend(), 0.28, accuracy: 0.001)
        XCTAssertNoThrow(try tracker.checkSpendCap())
    }
    
    func testRecordUsageSonnetRates() {
        // Claude Sonnet: $3.00 / MTok in, $15.00 / MTok out
        // 1,000,000 input = 3.00 USD, 100,000 output = 1.50 USD -> 4.50 USD
        let cost = tracker.recordUsage(modelID: "claude-3-5-sonnet", inputTokens: 1_000_000, outputTokens: 100_000)
        XCTAssertEqual(cost, 4.50, accuracy: 0.001)
        XCTAssertEqual(tracker.currentSpend(), 4.50, accuracy: 0.001)
    }
    
    func testMonthlySpendCapExceededThrowsError() {
        tracker.resetForTesting(initialSpend: 9.95)
        XCTAssertNoThrow(try tracker.checkSpendCap())
        
        // Add 0.10 USD spend to push over $10.00 cap
        _ = tracker.recordUsage(modelID: "claude-3-5-haiku", inputTokens: 100_000, outputTokens: 10_000)
        XCTAssertGreaterThanOrEqual(tracker.currentSpend(), 10.0)
        
        XCTAssertThrowsError(try tracker.checkSpendCap()) { error in
            guard let spendError = error as? SpendCapError else {
                return XCTFail("Expected SpendCapError, got \(error)")
            }
            if case .monthlySpendCapExceeded(let current, let cap) = spendError {
                XCTAssertGreaterThanOrEqual(current, 10.0)
                XCTAssertEqual(cap, 10.0)
                XCTAssertTrue(spendError.localizedDescription.contains("monthly spend cap exceeded"))
            } else {
                XCTFail("Expected monthlySpendCapExceeded, got \(spendError)")
            }
        }
    }
    
    // MARK: - Update Limits
    
    func testUpdateLimitsDynamically() {
        tracker.updateLimits(monthlyCapUSD: 25.0, maxTokensPerTurn: 8192)
        
        // Old turn limit 4096 would fail for 5000, now it should pass
        XCTAssertNoThrow(try tracker.checkTurnTokenLimit(tokens: 5000))
        XCTAssertThrowsError(try tracker.checkTurnTokenLimit(tokens: 8193))
        
        // Old spend cap 10.0 would fail for 15.0, now 15.0 should pass under 25.0 cap
        tracker.resetForTesting(initialSpend: 15.0)
        XCTAssertNoThrow(try tracker.checkSpendCap())
        
        tracker.resetForTesting(initialSpend: 25.01)
        XCTAssertThrowsError(try tracker.checkSpendCap())
    }
}

/// A clock the daily-cap tests can move forward.
private final class TestClock: @unchecked Sendable {
    var date: Date
    init(_ date: Date) { self.date = date }
}

final class DailySpendCapTests: XCTestCase {
    private var stateURL: URL!
    private var clock: TestClock!

    override func setUp() {
        super.setUp()
        stateURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("spend-\(UUID().uuidString).json")
        // Noon, so moving one day forward never crosses into another month by accident.
        var components = DateComponents()
        components.year = 2026
        components.month = 12
        components.day = 2
        components.hour = 12
        clock = TestClock(Calendar.current.date(from: components)!)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: stateURL)
        super.tearDown()
    }

    private func makeTracker(monthlyCap: Double = 10.0) -> SpendCapTracker {
        let clock = self.clock!
        return SpendCapTracker(monthlyCapUSD: monthlyCap, stateFileURL: stateURL, now: { clock.date })
    }

    func testNoDailyCapByDefault() {
        let tracker = makeTracker()
        tracker.resetForTesting(initialSpend: 5.0, initialDailySpend: 5.0)
        XCTAssertNoThrow(try tracker.checkSpendCap())
        XCTAssertEqual(tracker.capUsage().map(\.period), [.month])
    }

    func testDailyCapBlocksOnceReached() {
        let tracker = makeTracker()
        tracker.updateDailyCap(usd: 1.0)
        tracker.resetForTesting(initialSpend: 0.0, initialDailySpend: 0.95)
        XCTAssertNoThrow(try tracker.checkSpendCap())

        // Haiku: 100,000 in = $0.08, so the day reaches $1.03.
        _ = tracker.recordUsage(modelID: "claude-haiku", inputTokens: 100_000, outputTokens: 0)
        XCTAssertEqual(tracker.currentDailySpend(), 1.03, accuracy: 0.001)
        XCTAssertThrowsError(try tracker.checkSpendCap()) { error in
            guard case .dailySpendCapExceeded(let current, let cap)? = error as? SpendCapError else {
                return XCTFail("Expected dailySpendCapExceeded, got \(error)")
            }
            XCTAssertEqual(current, 1.03, accuracy: 0.001)
            XCTAssertEqual(cap, 1.0)
        }
    }

    func testDailySpendResetsNextDayButMonthlyDoesNot() {
        let tracker = makeTracker()
        tracker.updateDailyCap(usd: 1.0)
        tracker.resetForTesting(initialSpend: 2.0, initialDailySpend: 1.5)
        XCTAssertThrowsError(try tracker.checkSpendCap())

        clock.date = clock.date.addingTimeInterval(24 * 60 * 60)
        XCTAssertNoThrow(try tracker.checkSpendCap())
        XCTAssertEqual(tracker.currentDailySpend(), 0.0, accuracy: 0.0001)
        XCTAssertEqual(tracker.currentSpend(), 2.0, accuracy: 0.0001)
    }

    func testDailySpendSurvivesRestartOnSameDay() {
        let first = makeTracker()
        first.resetForTesting(initialSpend: 3.0, initialDailySpend: 0.4)

        let second = makeTracker()
        XCTAssertEqual(second.currentDailySpend(), 0.4, accuracy: 0.0001)
        XCTAssertEqual(second.currentSpend(), 3.0, accuracy: 0.0001)
    }

    func testOldStateFileWithoutDayStillLoadsMonthlySpend() throws {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM"
        let payload: [String: Any] = ["month": formatter.string(from: clock.date), "spend": 4.25]
        try JSONSerialization.data(withJSONObject: payload).write(to: stateURL)

        let tracker = makeTracker()
        XCTAssertEqual(tracker.currentSpend(), 4.25, accuracy: 0.0001)
        XCTAssertEqual(tracker.currentDailySpend(), 0.0, accuracy: 0.0001)
    }

    func testCapsNearingLimitReportsEightyPercent() {
        let tracker = makeTracker(monthlyCap: 10.0)
        tracker.updateDailyCap(usd: 2.0)

        tracker.resetForTesting(initialSpend: 1.0, initialDailySpend: 1.0)
        XCTAssertTrue(tracker.capsNearingLimit().isEmpty)

        tracker.resetForTesting(initialSpend: 8.5, initialDailySpend: 1.7)
        let nearing = tracker.capsNearingLimit()
        XCTAssertEqual(Set(nearing.map(\.period)), [.day, .month])

        // A reached cap is reported by checkSpendCap, not as "nearing".
        tracker.resetForTesting(initialSpend: 8.5, initialDailySpend: 2.0)
        XCTAssertEqual(tracker.capsNearingLimit().map(\.period), [.month])
    }

    func testApplyReadsConfig() {
        let tracker = makeTracker()
        var config = PearlConfig()
        config.monthlySpendCapUSD = 20.0
        config.dailySpendCapUSD = 3.0
        config.maxTokensPerTurn = 8192
        tracker.apply(config)

        tracker.resetForTesting(initialSpend: 15.0, initialDailySpend: 2.5)
        XCTAssertNoThrow(try tracker.checkSpendCap())
        XCTAssertNoThrow(try tracker.checkTurnTokenLimit(tokens: 8000))
        tracker.resetForTesting(initialSpend: 15.0, initialDailySpend: 3.0)
        XCTAssertThrowsError(try tracker.checkSpendCap())
    }

    func testConfigDecodesWithoutDailyCapKey() throws {
        let json = #"{"monthlySpendCapUSD": 12.0}"#.data(using: .utf8)!
        let config = try JSONDecoder().decode(PearlConfig.self, from: json)
        XCTAssertEqual(config.dailySpendCapUSD, 0.0)
        XCTAssertEqual(config.monthlySpendCapUSD, 12.0)
    }
}
