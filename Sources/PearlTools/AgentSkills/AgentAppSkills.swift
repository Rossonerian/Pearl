import Foundation
import PearlCore

enum AppSkills {
    static var all: [AgentSkill] {
        [createNote, draftEmail, addReminder, addCalendarEvent, morningBrief, webLookup]
    }

    static let createNote = AgentSkill(
        name: "create_note",
        description: "Create a new note in Apple Notes with a title and body. Never deletes anything.",
        parameters: [
            SkillParameter(name: "title", description: "Note title", required: true),
            SkillParameter(name: "body", description: "Note text", required: false)
        ],
        risk: .safe
    ) { arguments, context in
        let title = try arguments.value("title", skill: "create_note")
        guard title.count <= 200 else {
            throw AgentSkillError.invalidArgument(skill: "create_note", name: "title", reason: "is longer than 200 characters")
        }
        return try await context.services.createNote(title, arguments.optionalValue("body") ?? "")
    }

    /// Creates a draft in Mail. This skill never sends. Sending is not a skill.
    static let draftEmail = AgentSkill(
        name: "draft_email",
        description: "Create an email draft in Apple Mail for review. Never sends the email.",
        parameters: [
            SkillParameter(name: "to", description: "Recipient email address", required: true),
            SkillParameter(name: "subject", description: "Subject line", required: true),
            SkillParameter(name: "body", description: "Message text", required: false)
        ],
        risk: .safe
    ) { arguments, context in
        let to = try arguments.value("to", skill: "draft_email")
        guard to.contains("@"), !to.contains(where: { $0.isWhitespace }) else {
            throw AgentSkillError.invalidArgument(skill: "draft_email", name: "to", reason: "must be an email address")
        }
        let subject = try arguments.value("subject", skill: "draft_email")
        let draft = try await context.services.createMailDraft(to, subject, arguments.optionalValue("body") ?? "")
        return draft + " Pearl does not send email. Review the draft in Mail and send it yourself."
    }

    /// The existing reminder tool has no due-date field, so a due date is written into the title.
    static let addReminder = AgentSkill(
        name: "add_reminder",
        description: "Add a reminder to Apple Reminders, with an optional due time written in its title.",
        parameters: [
            SkillParameter(name: "title", description: "Reminder text", required: true),
            SkillParameter(name: "due", description: "Due time, free text such as 'today 5pm'", required: false)
        ],
        risk: .safe
    ) { arguments, context in
        let title = try arguments.value("title", skill: "add_reminder")
        let text = arguments.optionalValue("due").map { "\(title) (due \($0))" } ?? title
        return try await context.services.addReminder(text)
    }

    static let addCalendarEvent = AgentSkill(
        name: "add_calendar_event",
        description: "Add an event to Apple Calendar. Give a start time and optionally an end time.",
        parameters: [
            SkillParameter(name: "title", description: "Event title", required: true),
            SkillParameter(name: "start", description: "Start, e.g. 'today 14:00' or 'yyyy-MM-dd HH:mm'", required: true),
            SkillParameter(name: "end", description: "End time in the same format (default one hour)", required: false)
        ],
        risk: .safe
    ) { arguments, context in
        let title = try arguments.value("title", skill: "add_calendar_event")
        let start = try arguments.value("start", skill: "add_calendar_event")
        return try await context.services.addCalendarEvent(title, start, arguments.optionalValue("end"))
    }

    static let morningBrief = AgentSkill(
        name: "morning_brief",
        description: "Spoken summary of today: calendar, reminders, unread mail count and battery. Read-only.",
        parameters: [],
        risk: .safe
    ) { _, context in
        let services = context.services
        let calendar = try? await services.calendarToday()
        let reminders = try? await services.reminderList()
        let unread = await services.unreadMailCount()
        let battery = try? await services.batteryStatus()
        return MorningBrief.format(
            now: context.now(),
            calendar: calendar,
            reminders: reminders,
            unreadMail: unread,
            battery: battery
        )
    }

    /// Opens a DuckDuckGo search in Safari, waits for the page and returns its readable text. No cloud APIs.
    static let webLookup = AgentSkill(
        name: "web_lookup",
        description: "Search the web in Safari and return the opened page's readable text. Read-only.",
        parameters: [
            SkillParameter(name: "query", description: "What to search for", required: true)
        ],
        risk: .safe
    ) { arguments, context in
        let query = try arguments.value("query", skill: "web_lookup")
        guard query.count <= 300 else {
            throw AgentSkillError.invalidArgument(skill: "web_lookup", name: "query", reason: "is longer than 300 characters")
        }
        let url = try webSearchURL(query: query)
        _ = try await context.services.openSearchPage(url)
        await context.services.pause(2.5)
        let text = try await context.services.readActiveTab()
        return "Searched for \"\(query)\". Page text: " + SkillText.spoken(text, limit: 1_200)
    }
}

extension AppSkills {
    /// Only RFC 3986 unreserved characters pass through; everything else, including spaces, quotes,
    /// ampersands and newlines, is percent-encoded. The scheme is always https and the host is fixed.
    static let queryAllowedCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    static func webSearchURL(query: String) throws -> String {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: queryAllowedCharacters),
              !encoded.isEmpty else {
            throw AgentSkillError.invalidArgument(skill: "web_lookup", name: "query", reason: "could not be encoded")
        }
        return "https://duckduckgo.com/?q=" + encoded
    }
}

/// Builds the spoken-friendly morning brief from already-fetched sections. Nil means that section is unavailable.
enum MorningBrief {
    static func format(now: Date, calendar: String?, reminders: String?, unreadMail: Int?, battery: String?) -> String {
        let hour = Calendar.current.component(.hour, from: now)
        let greeting = hour < 12 ? "Good morning" : (hour < 18 ? "Good afternoon" : "Good evening")
        let day = AgentFileOps.formatted(now, "EEEE, MMMM d")

        var lines = ["\(greeting). Here is your brief for \(day)."]
        lines.append("Calendar: " + (calendar.map { SkillText.spoken($0) } ?? "I could not read your calendar."))
        lines.append("Reminders: " + (reminders.map { SkillText.spoken($0) } ?? "I could not read your reminders."))
        if let unreadMail {
            lines.append("Mail: \(unreadMail) unread message\(unreadMail == 1 ? "" : "s").")
        } else {
            lines.append("Mail: the unread count is not available.")
        }
        lines.append("Battery: " + (battery.map { SkillText.spoken($0) } ?? "unavailable") + ".")
        return lines.joined(separator: "\n")
    }
}
