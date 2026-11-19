import Foundation

/// Small deterministic guards around a single turn: the current-time line, date correction for model
/// tool arguments, offline refusals, and the spoken form of a reply.
public enum TurnGuards {

    // MARK: - Current date and time

    /// Compact "Now:" line that every model turn carries, so any date the model produces is relative to today.
    public static func nowLine(_ now: Date = Date(), timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEEE, d MMMM yyyy, HH:mm"
        return "Now: \(formatter.string(from: now)) (\(timeZone.identifier))."
    }

    /// Replaces stale ISO dates (within the past year) in model tool arguments with today or tomorrow
    /// when the user said "today" or "tomorrow". Times after the date are kept.
    public static func correctDates(in response: ModelResponse, utterance: String, now: Date = Date()) -> ModelResponse {
        let lower = utterance.lowercased()
        let wantsTomorrow = lower.contains("tomorrow")
        guard wantsTomorrow || lower.contains("today") || lower.contains("tonight") else { return response }

        var calendar = Calendar.current
        calendar.timeZone = .current
        let startOfToday = calendar.startOfDay(for: now)
        // The day anchor comes from the shared resolver so "today" and "tomorrow" mean the same thing everywhere.
        let resolver = RelativeDateResolver(now: now, calendar: calendar)
        guard let anchor = resolver.date(for: wantsTomorrow ? "tomorrow" : "today"),
              let oneYearAgo = calendar.date(byAdding: .year, value: -1, to: now) else {
            return response
        }
        let targetPrefix = dayString(calendar.startOfDay(for: anchor), calendar: calendar)
        let calls = response.toolCalls.map { call -> ModelToolCall in
            var args = call.arguments
            var changed = false
            for (key, value) in args {
                guard let parsed = leadingISODate(value, calendar: calendar),
                      parsed < startOfToday, parsed >= oneYearAgo else { continue }
                let suffix = value.dropFirst(10)
                args[key] = targetPrefix + suffix
                changed = true
            }
            return changed ? ModelToolCall(id: call.id, toolName: call.toolName, arguments: args) : call
        }
        return ModelResponse(
            content: response.content,
            toolCalls: calls,
            usage: response.usage,
            providerName: response.providerName,
            modelID: response.modelID,
            isLocal: response.isLocal,
            badge: response.badge
        )
    }

    private static func leadingISODate(_ value: String, calendar: Calendar) -> Date? {
        let prefix = String(value.prefix(10))
        guard prefix.count == 10, prefix.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else {
            return nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: prefix).map { calendar.startOfDay(for: $0) }
    }

    private static func dayString(_ date: Date, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    // MARK: - Offline refusals

    private static let liveInfoPatterns: [NSRegularExpression] = [
        #"\bweather\b"#,
        #"\b(?:stock|share)\s+price\b"#,
        #"\b(?:bitcoin|ethereum|crypto(?:currency)?|gold|oil)\s+price\b"#,
        #"\bprice\s+of\s+(?:bitcoin|ethereum|gold|oil|apple|tesla|nvidia)\b"#,
        #"\bexchange\s+rate\b"#,
        #"\b(?:latest|today'?s|top)\s+(?:news|headlines)\b|\bheadlines\b"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    /// A plain refusal for requests that need live data Pearl cannot reach offline. Nil when the request is answerable.
    /// Only consulted after the deterministic router and skills have declined, so routed tools still win.
    public static func offlineRefusal(for utterance: String) -> String? {
        let range = NSRange(utterance.startIndex..., in: utterance)
        guard liveInfoPatterns.contains(where: { $0.firstMatch(in: utterance, options: [], range: range) != nil }) else {
            return nil
        }
        return "I can't check live weather, prices or news from here, because I have no live web access. The Weather app, a browser or a news site will have the latest."
    }

    // MARK: - Spoken form

    /// Full standalone sentence for text-to-speech. Markdown is removed, lists become a short spoken sentence
    /// (first three items, then a count), and a final full stop is added. Nil when there is nothing to say.
    public static func spokenText(for text: String) -> String? {
        let plain = OutputDirector.shared.stripMarkdownForSpeech(text)
        let lines = plain
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }

        var sentence: String
        if lines.count == 1 {
            sentence = lines[0]
        } else {
            let items = lines.prefix(3).map { item -> String in
                var cleaned = item
                while let last = cleaned.last, ".;:,".contains(last) { cleaned.removeLast() }
                return cleaned
            }
            let joined = joinForSpeech(items)
            let remaining = lines.count - items.count
            sentence = remaining > 0
                ? "\(joined), and \(remaining) more, shown on screen"
                : joined
        }
        if let last = sentence.last, !".!?".contains(last) {
            sentence += "."
        }
        return sentence
    }

    private static func joinForSpeech(_ items: [String]) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        case 2: return "\(items[0]) and \(items[1])"
        default: return items.dropLast().joined(separator: ", ") + " and " + items[items.count - 1]
        }
    }
}
