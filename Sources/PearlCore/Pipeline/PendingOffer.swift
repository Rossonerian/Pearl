import Foundation

/// A concrete action Pearl proposed ("want me to open the Weather app?") that it has not run yet.
public struct OfferProposal: Sendable, Equatable {
    /// Short phrase for the reply, such as "open the Weather app".
    public let description: String
    /// Utterance re-run through the normal pipeline (router, policy, confirmations) when the user accepts.
    public let request: String

    public init(description: String, request: String) {
        self.description = description
        self.request = request
    }
}

/// An offer waiting for the user's answer. It expires `lifetime` seconds after it was made.
public struct PendingOffer: Sendable, Equatable {
    public static let lifetime: TimeInterval = 60

    public let proposal: OfferProposal
    public let expiresAt: Date

    public init(proposal: OfferProposal, expiresAt: Date) {
        self.proposal = proposal
        self.expiresAt = expiresAt
    }
}

/// Recognises a plain "yes" to an offer. Whole-utterance matches only, so "yes, but not that" is not an acceptance.
public enum OfferReplyClassifier {
    private static let acceptances: Set<String> = [
        "yes", "yeah", "yep", "yup", "sure", "ok", "okay",
        "please", "yes please", "yeah please", "sure please", "please do", "do it", "do it please",
        "go ahead", "go ahead please", "yes do it", "yes go ahead", "go for it", "sounds good"
    ]

    public static func isAcceptance(_ utterance: String) -> Bool {
        acceptances.contains(normalize(utterance))
    }

    static func normalize(_ text: String) -> String {
        let punctuation = CharacterSet(charactersIn: ".,!?;:")
        let spaced = text.lowercased().unicodeScalars.map { punctuation.contains($0) ? " " : String($0) }.joined()
        return spaced.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

/// Holds at most one pending offer per session. Thread-safe; the clock is injectable for tests.
public final class PendingOfferStore: @unchecked Sendable {
    private let lock = NSLock()
    private var offers: [String: PendingOffer] = [:]
    private let clock: @Sendable () -> Date

    public init(clock: @escaping @Sendable () -> Date = { Date() }) {
        self.clock = clock
    }

    /// Records an offer for the session, replacing any earlier one.
    public func set(_ proposal: OfferProposal, sessionID: String) {
        let offer = PendingOffer(proposal: proposal, expiresAt: clock().addingTimeInterval(PendingOffer.lifetime))
        lock.lock()
        offers[sessionID] = offer
        lock.unlock()
    }

    /// Removes and returns the session's offer. An expired offer is dropped and yields nil.
    public func take(sessionID: String) -> PendingOffer? {
        lock.lock()
        defer { lock.unlock() }
        guard let offer = offers.removeValue(forKey: sessionID) else { return nil }
        return offer.expiresAt > clock() ? offer : nil
    }

    public func clear(sessionID: String) {
        lock.lock()
        offers.removeValue(forKey: sessionID)
        lock.unlock()
    }
}

/// Whole-utterance global stop phrases. Anything with an object ("stop the timer") is not a stop.
public enum KillSwitchPhrase {
    private static let globalStops: Set<String> = [
        "stop", "stop everything", "stop pearl", "cancel that", "abort",
        "stop the task", "stop the agent", "stop task", "stop agent"
    ]

    public static func isGlobalStop(_ utterance: String) -> Bool {
        globalStops.contains(OfferReplyClassifier.normalize(utterance))
    }
}
