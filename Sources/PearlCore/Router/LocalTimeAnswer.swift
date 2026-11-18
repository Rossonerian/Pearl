import Foundation

/// Deterministic answers for clock and calendar questions ("what time is it", "what's the date",
/// "what time is it in Tokyo"). The answer comes from the system clock, so no model is involved and a
/// model can never refuse a question the Mac can answer itself.
public enum LocalTimeAnswer {
    public enum Kind: String, Sendable {
        case time
        case date
    }

    /// Common cities mapped to IANA time zones. Keys are lowercase.
    public static let cityTimeZones: [String: String] = [
        "london": "Europe/London", "paris": "Europe/Paris", "berlin": "Europe/Berlin",
        "madrid": "Europe/Madrid", "rome": "Europe/Rome", "amsterdam": "Europe/Amsterdam",
        "moscow": "Europe/Moscow", "dubai": "Asia/Dubai", "cairo": "Africa/Cairo",
        "johannesburg": "Africa/Johannesburg", "lagos": "Africa/Lagos", "nairobi": "Africa/Nairobi",
        "mumbai": "Asia/Kolkata", "delhi": "Asia/Kolkata", "bangalore": "Asia/Kolkata",
        "singapore": "Asia/Singapore", "hong kong": "Asia/Hong_Kong", "shanghai": "Asia/Shanghai",
        "beijing": "Asia/Shanghai", "tokyo": "Asia/Tokyo", "seoul": "Asia/Seoul",
        "sydney": "Australia/Sydney", "melbourne": "Australia/Melbourne", "auckland": "Pacific/Auckland",
        "new york": "America/New_York", "nyc": "America/New_York", "toronto": "America/Toronto",
        "chicago": "America/Chicago", "denver": "America/Denver", "phoenix": "America/Phoenix",
        "los angeles": "America/Los_Angeles", "san francisco": "America/Los_Angeles",
        "seattle": "America/Los_Angeles", "vancouver": "America/Vancouver",
        "sao paulo": "America/Sao_Paulo", "mexico city": "America/Mexico_City"
    ]

    /// Phrases that ask for the time, lowercase, without trailing punctuation.
    static let timePhrases: [String] = [
        "what time is it", "what's the time", "whats the time", "what is the time",
        "what's the current time", "whats the current time", "what is the current time",
        "current time", "tell me the time", "do you know the time", "time is it"
    ]

    /// Phrases that ask for the date or day, lowercase, without trailing punctuation.
    static let datePhrases: [String] = [
        "what's the date", "whats the date", "what is the date",
        "what's today's date", "whats todays date", "what is today's date", "what is todays date",
        "what date is it", "what day is it", "what day is today", "what day of the week is it"
    ]

    /// Matches a normalised utterance (already lowercased and with the wake word removed).
    /// Returns router arguments (`kind`, and `city` when one was named), or nil when the utterance is not a clock question.
    public static func match(_ utterance: String) -> [String: String]? {
        var text = utterance
            .lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = text.last, "?!.".contains(last) {
            text.removeLast()
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        for (phrases, kind) in [(timePhrases, Kind.time), (datePhrases, Kind.date)] {
            for phrase in phrases {
                if [phrase, phrase + " now", phrase + " right now", phrase + " today"].contains(text) {
                    return ["kind": kind.rawValue]
                }
                if text.hasPrefix(phrase + " in ") {
                    let city = String(text.dropFirst(phrase.count + 4)).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !city.isEmpty else { return nil }
                    return ["kind": kind.rawValue, "city": city]
                }
            }
        }
        return nil
    }

    /// Builds the spoken/displayed answer. `now` is injectable for tests.
    public static func reply(arguments: [String: String], now: Date = Date(), localZone: TimeZone = .current) -> String {
        let kind = Kind(rawValue: arguments["kind"] ?? "time") ?? .time
        let requestedCity = arguments["city"]?.trimmingCharacters(in: .whitespacesAndNewlines)

        var zone = localZone
        var place: String? = nil
        var unknownCity: String? = nil
        if let city = requestedCity, !city.isEmpty {
            if let id = cityTimeZones[city.lowercased()], let known = TimeZone(identifier: id) {
                zone = known
                place = city.capitalized
            } else {
                unknownCity = city
            }
        }

        let abbreviation = zone.abbreviation(for: now) ?? zone.identifier
        let body: String
        switch kind {
        case .time:
            let formatter = makeFormatter("h:mm a", zone: zone)
            let clock = formatter.string(from: now)
            if let place {
                body = "It's \(clock) in \(place) (\(abbreviation))."
            } else {
                body = "It's \(clock) here (\(abbreviation))."
            }
        case .date:
            let formatter = makeFormatter("EEEE, d MMMM yyyy", zone: zone)
            let day = formatter.string(from: now)
            if let place {
                body = "In \(place) it's \(day)."
            } else {
                body = "Today is \(day)."
            }
        }

        if let unknownCity {
            return "I don't have a time zone for \(unknownCity) yet. \(body)"
        }
        return body
    }

    private static func makeFormatter(_ format: String, zone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = format
        return formatter
    }
}
