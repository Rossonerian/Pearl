import Foundation

public enum SpendCapError: LocalizedError, Sendable, Equatable {
    case monthlySpendCapExceeded(current: Double, cap: Double)
    case dailySpendCapExceeded(current: Double, cap: Double)
    case exceededPerTurnTokenCap(requested: Int, max: Int)
    
    public var errorDescription: String? {
        switch self {
        case .monthlySpendCapExceeded(let current, let cap):
            return String(format: "Frontier monthly spend cap exceeded: current $%.2f exceeds cap of $%.2f. Cloud calls halted.", current, cap)
        case .dailySpendCapExceeded(let current, let cap):
            return String(format: "Frontier daily spend cap reached: $%.2f of $%.2f today. Cloud calls resume tomorrow.", current, cap)
        case .exceededPerTurnTokenCap(let requested, let max):
            return "Requested tokens (\(requested)) exceeds maximum allowed tokens per turn (\(max))."
        }
    }
}

/// How close one spend cap is to being reached.
public struct SpendCapUsage: Sendable, Equatable {
    public enum Period: String, Sendable {
        case day
        case month
    }

    public let period: Period
    public let spentUSD: Double
    public let capUSD: Double

    /// Spent divided by cap, or 0 when the cap is not positive.
    public var fraction: Double {
        capUSD > 0 ? spentUSD / capUSD : 0
    }
}

public final class SpendCapTracker: @unchecked Sendable {
    public static let shared = SpendCapTracker()

    /// Share of a cap at which Settings shows a warning.
    public static let warningFraction = 0.8
    
    private var monthlyCapUSD: Double
    /// Daily cloud spend cap in USD. 0 means no daily cap.
    private var dailyCapUSD: Double = 0.0
    private var maxTokensPerTurn: Int
    private var currentMonthSpendUSD: Double = 0.0
    private var currentMonthKey: String = ""
    private var currentDaySpendUSD: Double = 0.0
    private var currentDayKey: String = ""
    private let customStateFileURL: URL?
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    
    public init(
        monthlyCapUSD: Double = 10.0,
        maxTokensPerTurn: Int = 4096,
        stateFileURL: URL? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.monthlyCapUSD = monthlyCapUSD
        self.maxTokensPerTurn = maxTokensPerTurn
        self.customStateFileURL = stateFileURL
        self.now = now
        self.currentMonthKey = SpendCapTracker.monthIdentifier(for: now())
        self.currentDayKey = SpendCapTracker.dayIdentifier(for: now())
        loadPersistedSpend()
    }
    
    public func updateLimits(monthlyCapUSD: Double, maxTokensPerTurn: Int) {
        lock.lock()
        defer { lock.unlock() }
        self.monthlyCapUSD = monthlyCapUSD
        self.maxTokensPerTurn = maxTokensPerTurn
    }

    /// Sets the daily cloud spend cap in USD. 0 or less turns the daily cap off.
    public func updateDailyCap(usd: Double) {
        lock.lock()
        defer { lock.unlock() }
        self.dailyCapUSD = max(0, usd)
    }

    /// Applies every limit stored in `config`. Called at launch and whenever Settings saves.
    public func apply(_ config: PearlConfig) {
        updateLimits(monthlyCapUSD: config.monthlySpendCapUSD, maxTokensPerTurn: config.maxTokensPerTurn)
        updateDailyCap(usd: config.dailySpendCapUSD)
    }
    
    public func checkSpendCap() throws {
        lock.lock()
        defer { lock.unlock() }
        checkAndRotateMonthIfNeeded()
        
        if currentMonthSpendUSD >= monthlyCapUSD {
            throw SpendCapError.monthlySpendCapExceeded(current: currentMonthSpendUSD, cap: monthlyCapUSD)
        }
        if dailyCapUSD > 0, currentDaySpendUSD >= dailyCapUSD {
            throw SpendCapError.dailySpendCapExceeded(current: currentDaySpendUSD, cap: dailyCapUSD)
        }
    }
    
    public func checkTurnTokenLimit(tokens: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        if tokens > maxTokensPerTurn {
            throw SpendCapError.exceededPerTurnTokenCap(requested: tokens, max: maxTokensPerTurn)
        }
    }
    
    @discardableResult
    public func recordUsage(modelID: String, inputTokens: Int, outputTokens: Int) -> Double {
        lock.lock()
        defer { lock.unlock() }
        checkAndRotateMonthIfNeeded()
        
        let cost = calculateCost(modelID: modelID, inputTokens: inputTokens, outputTokens: outputTokens)
        currentMonthSpendUSD += cost
        currentDaySpendUSD += cost
        persistSpend()
        return cost
    }
    
    public func currentSpend() -> Double {
        lock.lock()
        defer { lock.unlock() }
        checkAndRotateMonthIfNeeded()
        return currentMonthSpendUSD
    }

    /// Estimated cloud spend since local midnight.
    public func currentDailySpend() -> Double {
        lock.lock()
        defer { lock.unlock() }
        checkAndRotateMonthIfNeeded()
        return currentDaySpendUSD
    }

    /// One entry per active cap (the daily cap only when it is set).
    public func capUsage() -> [SpendCapUsage] {
        lock.lock()
        defer { lock.unlock() }
        checkAndRotateMonthIfNeeded()
        var usage: [SpendCapUsage] = []
        if dailyCapUSD > 0 {
            usage.append(SpendCapUsage(period: .day, spentUSD: currentDaySpendUSD, capUSD: dailyCapUSD))
        }
        usage.append(SpendCapUsage(period: .month, spentUSD: currentMonthSpendUSD, capUSD: monthlyCapUSD))
        return usage
    }

    /// Caps at or past `warningFraction` but not yet reached. Reached caps are reported by `checkSpendCap()`.
    public func capsNearingLimit() -> [SpendCapUsage] {
        capUsage().filter { $0.fraction >= SpendCapTracker.warningFraction && $0.fraction < 1.0 }
    }
    
    public func resetForTesting(initialSpend: Double = 0.0, initialDailySpend: Double = 0.0) {
        lock.lock()
        defer { lock.unlock() }
        self.currentMonthKey = SpendCapTracker.monthIdentifier(for: now())
        self.currentDayKey = SpendCapTracker.dayIdentifier(for: now())
        self.currentMonthSpendUSD = initialSpend
        self.currentDaySpendUSD = initialDailySpend
        persistSpend()
    }
    
    private static func monthIdentifier(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM"
        return formatter.string(from: date)
    }

    private static func dayIdentifier(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
    
    /// Rolls the month and the day counters over. The name is kept from before the daily cap existed.
    private func checkAndRotateMonthIfNeeded() {
        let date = now()
        var changed = false
        let month = SpendCapTracker.monthIdentifier(for: date)
        if month != currentMonthKey {
            currentMonthKey = month
            currentMonthSpendUSD = 0.0
            changed = true
        }
        let day = SpendCapTracker.dayIdentifier(for: date)
        if day != currentDayKey {
            currentDayKey = day
            currentDaySpendUSD = 0.0
            changed = true
        }
        if changed {
            persistSpend()
        }
    }
    
    private func calculateCost(modelID: String, inputTokens: Int, outputTokens: Int) -> Double {
        let lower = modelID.lowercased()
        let inputRate: Double
        let outputRate: Double
        
        if lower.contains("haiku") {
            // Claude Haiku: $0.80 / MTok in, $4.00 / MTok out
            inputRate = 0.80 / 1_000_000.0
            outputRate = 4.00 / 1_000_000.0
        } else if lower.contains("sonnet") {
            // Claude Sonnet: $3.00 / MTok in, $15.00 / MTok out
            inputRate = 3.00 / 1_000_000.0
            outputRate = 15.00 / 1_000_000.0
        } else {
            // Conservative fallback: $1.00 / MTok in, $5.00 / MTok out
            inputRate = 1.00 / 1_000_000.0
            outputRate = 5.00 / 1_000_000.0
        }
        
        return (Double(inputTokens) * inputRate) + (Double(outputTokens) * outputRate)
    }
    
    private var stateFileURL: URL {
        if let customStateFileURL = customStateFileURL {
            return customStateFileURL
        }
        return PearlStoragePaths.fileURL(named: "spend_tracker.json")
    }
    
    private func loadPersistedSpend() {
        guard let data = try? Data(contentsOf: stateFileURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let month = json["month"] as? String,
              let spend = json["spend"] as? Double else {
            return
        }
        if month == currentMonthKey {
            currentMonthSpendUSD = spend
        }
        // Files written before the daily cap existed have no "day" key; the day then starts at 0.
        if let day = json["day"] as? String, day == currentDayKey,
           let daySpend = json["daySpend"] as? Double {
            currentDaySpendUSD = daySpend
        }
    }
    
    private func persistSpend() {
        let payload: [String: Any] = [
            "month": currentMonthKey,
            "spend": currentMonthSpendUSD,
            "day": currentDayKey,
            "daySpend": currentDaySpendUSD
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            try? data.write(to: stateFileURL, options: .atomic)
        }
    }
}
