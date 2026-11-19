import Foundation

/// A resolved calendar range. `start` is inclusive and `end` is exclusive.
public struct ResolvedDateWindow: Sendable, Equatable {
    public let start: Date
    public let end: Date
    /// Normalised phrase that produced the window, such as "tomorrow" or "this week".
    public let label: String

    public init(start: Date, end: Date, label: String) {
        self.start = start
        self.end = end
        self.label = label
    }
}

/// Small regex helper shared by the router phrase parsers. Unmatched groups come back as empty strings.
enum RouterRegex {
    static func groups(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        var result: [String] = []
        if match.numberOfRanges > 1 {
            for idx in 1..<match.numberOfRanges {
                let range = match.range(at: idx)
                result.append(range.location == NSNotFound ? "" : ns.substring(with: range))
            }
        }
        return result
    }

    static func matches(_ pattern: String, in text: String) -> Bool {
        groups(pattern, in: text) != nil
    }
}

/// Parses spoken durations such as "1 minute", "90 seconds", "1h 30m", "an hour and a half" and "half an hour".
public enum DurationPhrase {
    public struct Extraction: Sendable, Equatable {
        public let seconds: TimeInterval
        /// The input with every duration phrase removed, whitespace collapsed (label text for timers).
        public let remainder: String
    }

    private static let numberWords: [String: Double] = [
        "a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
        "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12,
        "fifteen": 15, "twenty": 20, "thirty": 30, "forty": 40, "forty-five": 45,
        "fifty": 50, "sixty": 60, "ninety": 90
    ]

    private static let pattern: String = {
        let words = numberWords.keys.sorted { $0.count > $1.count }.joined(separator: "|")
        let units = "hours?|hrs?|h|minutes?|mins?|m|seconds?|secs?|s"
        return #"(?:(\d+(?:\.\d+)?)|\b(\#(words))\b)\s*(\#(units))(?![a-z])"# +
            #"|\b(half\s+an?\s+hour|half\s+an?\s+minute|half\s+hour)\b"#
    }()

    /// Total seconds for every duration phrase in `text`, or nil when there is none.
    public static func extract(_ text: String) -> Extraction? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return nil }

        var total: Double = 0
        for match in matches {
            if match.range(at: 4).location != NSNotFound {
                let phrase = ns.substring(with: match.range(at: 4)).lowercased()
                total += phrase.contains("hour") ? 1800 : 30
                continue
            }
            let numberRange = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            let numberText = ns.substring(with: numberRange).lowercased()
            let unit = ns.substring(with: match.range(at: 3)).lowercased()
            let value: Double
            if let parsed = Double(numberText) {
                value = parsed
            } else if let word = numberWords[numberText] {
                value = word
            } else {
                continue
            }
            total += value * multiplier(for: unit)
        }
        guard total > 0 else { return nil }

        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            mutable.replaceCharacters(in: match.range, with: " ")
        }
        let remainder = (mutable as String)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return Extraction(seconds: total, remainder: remainder)
    }

    /// Convenience: seconds only, requiring the whole input to be a duration.
    public static func parse(_ text: String) -> TimeInterval? {
        guard let extraction = extract(text), extraction.remainder.isEmpty else { return nil }
        return extraction.seconds
    }

    /// Spoken-friendly duration such as "1 hour 30 minutes" or "45 seconds".
    public static func describe(seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.up)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        var parts: [String] = []
        if hours > 0 { parts.append("\(hours) hour\(hours == 1 ? "" : "s")") }
        if minutes > 0 { parts.append("\(minutes) minute\(minutes == 1 ? "" : "s")") }
        if secs > 0 || parts.isEmpty { parts.append("\(secs) second\(secs == 1 ? "" : "s")") }
        return parts.joined(separator: " ")
    }

    private static func multiplier(for unit: String) -> Double {
        if unit.hasPrefix("h") { return 3600 }
        if unit.hasPrefix("m") { return 60 }
        return 1
    }
}

/// Deterministic date resolution for phrases such as "today", "next week", "friday", "in 2 hours",
/// "tomorrow at 5pm" and "Dec 3". Every answer comes from the injected clock and calendar, so the same
/// phrase always resolves the same way for a given moment. No model is involved.
public struct RelativeDateResolver: Sendable {
    public let now: Date
    public let calendar: Calendar

    public init(now: Date = Date(), calendar: Calendar = .current) {
        self.now = now
        self.calendar = calendar
    }

    /// Lowercases, trims and removes trailing sentence punctuation.
    public static func normalize(_ phrase: String) -> String {
        var text = phrase
            .lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = text.last, "?!.,".contains(last) {
            text.removeLast()
        }
        return text
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// Calendar windows: "today", "tomorrow", "this week", "next week", "next 3 days", "friday", "dec 3".
    public func window(for phrase: String) -> ResolvedDateWindow? {
        let p = Self.normalize(phrase)
        guard !p.isEmpty else { return nil }
        let today = calendar.startOfDay(for: now)

        switch p {
        case "today", "today's", "todays":
            return ResolvedDateWindow(start: today, end: dayOffset(0, from: today, days: 1), label: "today")
        case "tomorrow":
            return ResolvedDateWindow(start: dayOffset(1, from: today, days: 0), end: dayOffset(1, from: today, days: 1), label: "tomorrow")
        case "yesterday":
            return ResolvedDateWindow(start: dayOffset(-1, from: today, days: 0), end: today, label: "yesterday")
        case "this morning":
            return ResolvedDateWindow(start: today, end: hour(12, on: today), label: "this morning")
        case "this afternoon":
            return ResolvedDateWindow(start: hour(12, on: today), end: hour(17, on: today), label: "this afternoon")
        case "this evening":
            return ResolvedDateWindow(start: hour(17, on: today), end: dayOffset(0, from: today, days: 1), label: "this evening")
        case "tonight":
            return ResolvedDateWindow(start: hour(18, on: today), end: dayOffset(0, from: today, days: 1), label: "tonight")
        case "this week":
            guard let interval = calendar.dateInterval(of: .weekOfYear, for: now) else { return nil }
            return ResolvedDateWindow(start: today, end: interval.end, label: "this week")
        case "next week":
            guard let interval = calendar.dateInterval(of: .weekOfYear, for: now),
                  let end = calendar.date(byAdding: .day, value: 7, to: interval.end) else { return nil }
            return ResolvedDateWindow(start: interval.end, end: end, label: "next week")
        default:
            break
        }

        if let count = Self.dayCount(p) {
            return ResolvedDateWindow(
                start: today,
                end: dayOffset(0, from: today, days: count),
                label: "next \(count) days"
            )
        }

        if let day = dayStart(for: p) {
            let end = calendar.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86_400)
            return ResolvedDateWindow(start: day, end: end, label: p)
        }
        return nil
    }

    /// A single instant for due dates: "in 2 hours", "tomorrow at 5pm", "friday 9am", "tonight", "2026-12-01 14:00".
    /// A bare day ("tomorrow") resolves to 9:00 AM local time.
    public func date(for phrase: String) -> Date? {
        let p = Self.normalize(phrase)
        guard !p.isEmpty, p != "now" else { return nil }
        let today = calendar.startOfDay(for: now)

        if let iso = Self.parseStoredDate(p, calendar: calendar) {
            return iso
        }

        if p.hasPrefix("in "), let extraction = DurationPhrase.extract(String(p.dropFirst(3))),
           extraction.remainder.isEmpty {
            return now.addingTimeInterval(extraction.seconds)
        }

        if p == "tonight" {
            return hour(20, on: today)
        }

        if let groups = RouterRegex.groups(#"^(?:(.+?)\s+)?(?:at\s+)?(noon|midnight|\d{1,2}(?::\d{2})?\s*(?:am|pm|a\.m\.|p\.m\.)|\d{1,2}:\d{2}|\d{1,2})$"#, in: p),
           groups.count == 2 {
            let dayPart = groups[0]
            let timePart = groups[1]
            let isBareHour = RouterRegex.matches(#"^\d{1,2}$"#, in: timePart)
            if isBareHour && dayPart.isEmpty {
                return nil
            }
            let baseDay: Date
            if dayPart.isEmpty || dayPart == "tonight" || dayPart == "this evening" {
                baseDay = dayPart.isEmpty ? today : (dayStart(for: "today") ?? today)
            } else if let resolved = dayStart(for: dayPart) {
                baseDay = resolved
            } else {
                return nil
            }
            let clock: (hour: Int, minute: Int)?
            if isBareHour {
                clock = Self.bareHourClock(timePart, evening: dayPart == "tonight" || dayPart == "this evening")
            } else {
                clock = Self.timeOfDay(timePart)
            }
            guard let time = clock else { return nil }
            return calendar.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: baseDay)
        }

        if let day = dayStart(for: p) {
            return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day)
        }
        return nil
    }

    /// Splits a trailing due phrase off a reminder-style utterance.
    /// "call mom tomorrow at 5pm" becomes ("call mom", tomorrow 17:00). Returns nil when no suffix resolves.
    public func splitDueDate(from text: String) -> (title: String, due: Date)? {
        let words = text
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard words.count >= 2 else { return nil }
        for index in 1..<words.count {
            if words.count - index > 6 { continue }
            let suffix = words[index...].joined(separator: " ")
            guard let due = date(for: suffix) else { continue }
            var titleWords = Array(words[0..<index])
            while let last = titleWords.last?.lowercased(),
                  ["on", "at", "by", "for", "before", "this", "next", "in", "to"].contains(last) {
                titleWords.removeLast()
            }
            guard !titleWords.isEmpty else { continue }
            return (titleWords.joined(separator: " "), due)
        }
        return nil
    }

    /// Canonical local string used when a resolved date is handed to a tool: "yyyy-MM-dd HH:mm".
    public static func toolString(_ date: Date, calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    // MARK: - Helpers

    static func weekdayIndex(_ phrase: String) -> Int? {
        let table: [String: Int] = [
            "sunday": 1, "sun": 1, "monday": 2, "mon": 2, "tuesday": 3, "tue": 3, "tues": 3,
            "wednesday": 4, "wed": 4, "thursday": 5, "thu": 5, "thur": 5, "thurs": 5,
            "friday": 6, "fri": 6, "saturday": 7, "sat": 7
        ]
        return table[phrase]
    }

    static func timeOfDay(_ raw: String) -> (hour: Int, minute: Int)? {
        let s = raw.lowercased().replacingOccurrences(of: ".", with: "").replacingOccurrences(of: " ", with: "")
        if s == "noon" { return (12, 0) }
        if s == "midnight" { return (0, 0) }
        if let g = RouterRegex.groups(#"^(\d{1,2})(?::(\d{2}))?(am|pm)$"#, in: s),
           let h = Int(g[0]), (1...12).contains(h) {
            let minute = Int(g[1]) ?? 0
            guard (0...59).contains(minute) else { return nil }
            var hour = h % 12
            if g[2] == "pm" { hour += 12 }
            return (hour, minute)
        }
        if let g = RouterRegex.groups(#"^(\d{1,2}):(\d{2})$"#, in: s),
           let h = Int(g[0]), let m = Int(g[1]), (0...23).contains(h), (0...59).contains(m) {
            return (h, m)
        }
        return nil
    }

    private static func bareHourClock(_ raw: String, evening: Bool) -> (hour: Int, minute: Int)? {
        guard let h = Int(raw), (1...12).contains(h) else { return nil }
        if h == 12 { return (12, 0) }
        if evening { return (h + 12, 0) }
        if h <= 6 { return (h + 12, 0) }
        return (h, 0)
    }

    private static func dayCount(_ phrase: String) -> Int? {
        let words: [String: Int] = [
            "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7,
            "eight": 8, "nine": 9, "ten": 10, "fourteen": 14, "thirty": 30
        ]
        guard let groups = RouterRegex.groups(#"^(?:next\s+|the\s+next\s+)?(\d{1,2}|one|two|three|four|five|six|seven|eight|nine|ten|fourteen|thirty)\s+days$"#, in: phrase),
              let token = groups.first else { return nil }
        if let number = Int(token), number > 0 { return number }
        return words[token]
    }

    private static func parseStoredDate(_ p: String, calendar: Calendar) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.isLenient = false
        for format in ["yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: p) { return date }
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: p)
    }

    /// Start of the day that a day-level phrase names, or nil.
    private func dayStart(for phrase: String) -> Date? {
        let p = Self.normalize(phrase)
        let today = calendar.startOfDay(for: now)
        switch p {
        case "today", "today's", "todays", "tonight", "this evening", "this morning", "this afternoon":
            return today
        case "tomorrow":
            return dayOffset(1, from: today, days: 0)
        case "yesterday":
            return dayOffset(-1, from: today, days: 0)
        default:
            break
        }

        if p.hasPrefix("next ") {
            if let target = Self.weekdayIndex(String(p.dropFirst(5))) {
                return nextWeekday(target, includeToday: false, from: today)
            }
        }
        if p.hasPrefix("this ") {
            if let target = Self.weekdayIndex(String(p.dropFirst(5))) {
                return nextWeekday(target, includeToday: true, from: today)
            }
        }
        if let target = Self.weekdayIndex(p) {
            return nextWeekday(target, includeToday: true, from: today)
        }
        return explicitDay(p)
    }

    private func nextWeekday(_ target: Int, includeToday: Bool, from today: Date) -> Date? {
        let current = calendar.component(.weekday, from: today)
        var delta = (target - current + 7) % 7
        if !includeToday && delta == 0 { delta = 7 }
        return dayOffset(delta, from: today, days: 0)
    }

    /// Start of the day `offset + days` after `base`. Callers use `days: 1` to get the exclusive end of a day.
    private func dayOffset(_ offset: Int, from base: Date, days: Int) -> Date {
        let start = calendar.date(byAdding: .day, value: offset + days, to: base) ?? base
        return calendar.startOfDay(for: start)
    }

    private func hour(_ value: Int, on day: Date) -> Date {
        calendar.date(bySettingHour: value, minute: 0, second: 0, of: day) ?? day
    }

    private func explicitDay(_ phrase: String) -> Date? {
        var text = phrase
            .replacingOccurrences(of: #"(\d)(st|nd|rd|th)\b"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: ",", with: "")
        text = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !text.isEmpty else { return nil }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.isLenient = false

        for format in ["yyyy-MM-dd", "MM/dd/yyyy", "M/d/yyyy", "MMMM d yyyy", "MMM d yyyy", "d MMMM yyyy", "d MMM yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) {
                return calendar.startOfDay(for: date)
            }
        }
        for format in ["MM/dd", "M/d", "MMMM d", "MMM d", "d MMMM", "d MMM"] {
            formatter.dateFormat = format
            if let parsed = formatter.date(from: text) {
                var components = calendar.dateComponents([.month, .day], from: parsed)
                components.year = calendar.component(.year, from: now)
                if let date = calendar.date(from: components) {
                    return calendar.startOfDay(for: date)
                }
            }
        }
        return nil
    }
}
