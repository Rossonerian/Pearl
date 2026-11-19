import Foundation

/// Stops the model from claiming it performed an action when no tool actually ran successfully this turn.
///
/// Applied only to model-generated text. Deterministic tool paths report real tool results and are not checked.
public enum ActionClaimGuard {
    private static let claimPatterns: [NSRegularExpression] = [
        // "I set", "I've created", "I have just scheduled", "it's moved", "Pearl sent"
        #"\b(?:i(?:'ve| have)?|pearl(?:'s| has)?|it'?s|that'?s)\s+(?:just\s+|now\s+|successfully\s+|already\s+)?(?:set|created|added|scheduled|sent|moved|deleted|opened|saved|booked|renamed|trashed|closed)\b"#,
        // "Reminder set", "timer is scheduled", "the folder was created", "email has been sent"
        #"\b(?:reminder|timer|alarm|event|folder|file|task|email|message|draft|meeting)s?\s+(?:is\s+|has\s+been\s+|was\s+|been\s+)?(?:set|created|added|scheduled|sent|moved|deleted|opened|saved|booked)\b"#,
        // "all set", "I'm done", "I've done that"
        #"\b(?:all\s+set|i'?m\s+done|i\s+have\s+done|i'?ve\s+done)\b"#,
        // A reply that opens with "Done."
        #"(?m)^\s*done\b"#
    ].compactMap { pattern in
        try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    /// Returns `reply` unchanged unless it claims an action while no tool succeeded this turn.
    /// In that case it returns an honest offer to do the action.
    public static func check(reply: String, utterance: String, toolSucceeded: Bool) -> String {
        guard !toolSucceeded, containsClaim(reply) else { return reply }
        return "I haven't done that yet \u{2014} want me to \(restatedAction(from: utterance))?"
    }

    /// The offer behind `check`: the same action as a pending offer that re-runs `utterance`.
    /// Nil when `check` would keep the reply, or when the request is a question with no action to offer.
    public static func offerProposal(reply: String, utterance: String, toolSucceeded: Bool) -> OfferProposal? {
        guard !toolSucceeded, containsClaim(reply) else { return nil }
        let action = restatedAction(from: utterance)
        guard action != "do that" else { return nil }
        return OfferProposal(description: action, request: utterance.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// True when the text contains an action claim (set, created, sent, "Done." and similar).
    public static func containsClaim(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return claimPatterns.contains { $0.firstMatch(in: text, options: [], range: range) != nil }
    }

    /// Streaming gate for the on-device model. Partials are forwarded until the accumulated text shows an
    /// action claim; from then on nothing more is forwarded, and the guarded final text is delivered instead.
    public final class PartialGate: @unchecked Sendable {
        private let lock = NSLock()
        private let forward: @Sendable (String) -> Void
        private var held = false

        public init(forward: @escaping @Sendable (String) -> Void) {
            self.forward = forward
        }

        /// Whether a claim has stopped streaming for this turn.
        public var isHeld: Bool {
            lock.lock()
            defer { lock.unlock() }
            return held
        }

        /// Forwards `accumulated` unless it is, or has become, a claim.
        public func push(accumulated: String) {
            lock.lock()
            if !held && ActionClaimGuard.containsClaim(accumulated) {
                held = true
            }
            let shouldForward = !held
            lock.unlock()
            if shouldForward {
                forward(accumulated)
            }
        }
    }

    /// Turns the user's request into a short "want me to ..." phrase.
    static func restatedAction(from utterance: String) -> String {
        var text = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = text.last, "?.!".contains(last) {
            text.removeLast()
        }
        let lower = text.lowercased()
        let questionStarts = ["did ", "have ", "has ", "is ", "are ", "was ", "what", "why", "how", "when", "where", "who", "do you"]
        if questionStarts.contains(where: { lower.hasPrefix($0) }) {
            return "do that"
        }

        for prefix in ["please ", "pearl, ", "pearl ", "can you ", "could you ", "would you ", "will you "] {
            if lower.hasPrefix(prefix) {
                text = String(text.dropFirst(prefix.count))
                break
            }
        }
        if text.lowercased().hasPrefix("remind me to ") {
            text = "set a reminder to " + text.dropFirst("remind me to ".count)
        }
        guard !text.isEmpty, text.count <= 120 else { return "do that" }
        return text.prefix(1).lowercased() + text.dropFirst()
    }
}
