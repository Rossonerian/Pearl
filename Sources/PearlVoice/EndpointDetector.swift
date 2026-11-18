import Foundation

/// Decides when the user has finished an utterance.
///
/// Pure logic with no timers or audio, so it can be driven and tested with plain timestamps (seconds on a
/// monotonic clock such as `ProcessInfo.processInfo.systemUptime`).
///
/// Rules:
/// - Never ends before the user has produced speech (energy above threshold or a non-empty partial).
/// - After speech, waits `silenceThreshold(forPartial:)`: 1.8 s normally, 2.8 s when the partial looks unfinished
///   (trailing filler, conjunction, article, preposition or comma), 1.2 s when it ends with terminal punctuation.
/// - Any energy above `speechLevelThreshold` or any change in the partial resets the silence clock.
/// - Ends with `.noSpeech` if nothing is heard within `noSpeechTimeout`, and with `.maxDuration` at `maxUtterance`.
///
/// All constants are `public static` so the app can tune them later.
public struct EndpointDetector: Sendable {
    public static let baseSilence: TimeInterval = 1.8
    public static let incompleteSilence: TimeInterval = 2.8
    public static let terminalSilence: TimeInterval = 1.2
    public static let maxUtterance: TimeInterval = 30
    public static let noSpeechTimeout: TimeInterval = 8
    /// Normalized (0...1) smoothed mic level that counts as speech energy.
    public static let speechLevelThreshold: Float = 0.1

    /// Trailing words that signal the speaker is mid-thought.
    public static let incompleteCues: Set<String> = [
        "and", "but", "so", "or", "because", "if", "then", "when", "while", "though", "although",
        "the", "a", "an", "to", "of", "with", "for", "from", "in", "on", "at", "by", "about",
        "that", "which", "who", "my", "your", "our", "their", "is", "are", "was", "were", "it", "i",
        "um", "uh", "er", "hmm", "like", "well", "just", "also", "not"
    ]

    public enum Reason: Equatable, Sendable {
        case silence
        case maxDuration
        case noSpeech
    }

    public enum Decision: Equatable, Sendable {
        case wait
        case finish(Reason)
    }

    public let startTime: TimeInterval
    public private(set) var lastActivity: TimeInterval
    public private(set) var hasSpoken = false
    public private(set) var lastPartial = ""

    public init(startTime: TimeInterval) {
        self.startTime = startTime
        self.lastActivity = startTime
    }

    /// Feed a normalized mic level sample taken at `time`.
    public mutating func recordLevel(_ level: Float, at time: TimeInterval) {
        guard level >= Self.speechLevelThreshold else { return }
        markSpeech(at: time)
    }

    /// Feed the latest partial transcript taken at `time`. A changed, non-empty partial counts as speech.
    public mutating func recordPartial(_ text: String, at time: TimeInterval) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if trimmed != lastPartial {
            lastPartial = trimmed
            markSpeech(at: time)
        } else {
            hasSpoken = true
        }
    }

    public func evaluate(at now: TimeInterval) -> Decision {
        if now - startTime >= Self.maxUtterance {
            return .finish(.maxDuration)
        }
        guard hasSpoken else {
            return now - startTime >= Self.noSpeechTimeout ? .finish(.noSpeech) : .wait
        }
        let required = Self.silenceThreshold(forPartial: lastPartial)
        return now - lastActivity >= required ? .finish(.silence) : .wait
    }

    /// Silence needed before ending, based on how the last partial transcript ends.
    public static func silenceThreshold(forPartial text: String) -> TimeInterval {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return baseSilence }
        if endsWithTerminalPunctuation(trimmed) { return terminalSilence }
        if endsIncomplete(trimmed) { return incompleteSilence }
        return baseSilence
    }

    public static func endsWithTerminalPunctuation(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: .whitespacesAndNewlines).last else { return false }
        return ".!?…".contains(last)
    }

    public static func endsIncomplete(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return false }
        if ",;:".contains(last) { return true }
        let lastWord = trimmed
            .split(whereSeparator: { $0.isWhitespace })
            .last
            .map { String($0).trimmingCharacters(in: .punctuationCharacters).lowercased() } ?? ""
        return !lastWord.isEmpty && incompleteCues.contains(lastWord)
    }

    private mutating func markSpeech(at time: TimeInterval) {
        hasSpoken = true
        lastActivity = max(lastActivity, time)
    }
}
