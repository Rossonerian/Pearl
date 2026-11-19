import Foundation

/// A question about the user's own calendar, reminders or day. These are answered only from list-tool results,
/// never from the model's memory or imagination.
public enum PersonalDataKind: Equatable, Sendable {
    case calendar(window: String)
    case reminders
    case daySummary(window: String)

    /// Tool calls that ground this answer, in order, with their arguments.
    public var toolCalls: [(name: String, arguments: [String: String])] {
        switch self {
        case .calendar(let window):
            return [("list_calendar_events", ["time_window": window])]
        case .reminders:
            return [("reminder", ["action": "list"])]
        case .daySummary(let window):
            return [
                ("list_calendar_events", ["time_window": window]),
                ("reminder", ["action": "list"])
            ]
        }
    }

    public static func == (lhs: PersonalDataKind, rhs: PersonalDataKind) -> Bool {
        switch (lhs, rhs) {
        case (.calendar(let a), .calendar(let b)): return a == b
        case (.reminders, .reminders): return true
        case (.daySummary(let a), .daySummary(let b)): return a == b
        default: return false
        }
    }
}

public enum PersonalDataGrounding {
    private static let calendarWords: Set<String> = ["calendar", "schedule", "agenda", "appointment", "appointments", "meeting", "meetings", "event", "events"]
    private static let reminderWords: Set<String> = ["reminder", "reminders", "todo", "to-do", "todos"]
    /// Words that ask to change something. Such requests are never answered by listing.
    private static let writeWords: Set<String> = [
        "create", "add", "schedule", "book", "set", "move", "cancel", "delete", "reschedule", "remind", "make", "new"
    ]
    private static let ownershipWords: Set<String> = ["my", "i", "i've", "i'm", "do", "what's", "whats", "anything", "on", "due", "list", "show", "any", "today", "tomorrow", "for", "this", "week", "next", "have", "left"]

    /// Detects a personal-data question. Nil for anything else, including requests that change data.
    public static func kind(for utterance: String) -> PersonalDataKind? {
        let lower = utterance.lowercased()
        let words = Set(lower.split { !($0.isLetter || $0 == "-" || $0 == "'") }.map(String.init))
        guard words.isDisjoint(with: writeWords), !lower.contains("remind me") else { return nil }

        let window = window(for: lower)
        if lower.contains("my day") || lower.contains("day ahead") || lower.contains("my agenda") {
            return .daySummary(window: window)
        }
        if !words.isDisjoint(with: reminderWords), !words.isDisjoint(with: ownershipWords) {
            return .reminders
        }
        if !words.isDisjoint(with: calendarWords), !words.isDisjoint(with: ownershipWords) {
            return .calendar(window: window)
        }
        return nil
    }

    static func window(for lower: String) -> String {
        if lower.contains("tomorrow") { return "tomorrow" }
        if lower.contains("this week") { return "this week" }
        return "today"
    }
}
