import AppKit
import Foundation
import PearlCore
import PDFKit

/// A parameter a skill accepts. Values arrive as strings and are validated by `AgentSkillCatalog`.
public struct SkillParameter: Sendable, Equatable {
    public let name: String
    public let description: String
    public let required: Bool
    public let allowedValues: [String]?

    public init(name: String, description: String, required: Bool, allowedValues: [String]? = nil) {
        self.name = name
        self.description = description
        self.required = required
        self.allowedValues = allowedValues
    }
}

/// One named, parameterized job. The model picks a skill and fills its parameters; it never writes code.
public struct AgentSkill: Sendable {
    public typealias Body = @Sendable (_ arguments: [String: String], _ context: AgentSkillContext) async throws -> String

    /// Model-facing descriptions stay short so the brain prompt stays small.
    public static let maxDescriptionLength = 100

    public let name: String
    public let description: String
    public let parameters: [SkillParameter]
    /// `.safe` runs without asking. `.confirm` runs only when the runner passes `userConfirmed`.
    /// `.forbidden` never runs.
    public let risk: ActionRisk
    public let run: Body

    public init(
        name: String,
        description: String,
        parameters: [SkillParameter],
        risk: ActionRisk,
        run: @escaping Body
    ) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.risk = risk
        self.run = run
    }
}

/// Everything a skill may touch. Tests inject temp folders, a private undo journal and stub services.
public struct AgentSkillContext: Sendable {
    public typealias Audit = @Sendable (_ skill: String, _ arguments: [String: String], _ succeeded: Bool) async -> Void

    public let homeDirectory: URL
    /// Approved-folder checks. Every file operation goes through this.
    public let validator: FolderAllowlistValidator
    /// Reversible operations register their undo here.
    public let undoJournal: UndoJournal
    public let services: AgentSkillServices
    public let audit: Audit
    public let now: @Sendable () -> Date

    public init(
        homeDirectory: URL,
        validator: FolderAllowlistValidator,
        undoJournal: UndoJournal,
        services: AgentSkillServices,
        audit: @escaping Audit,
        now: @escaping @Sendable () -> Date
    ) {
        self.homeDirectory = homeDirectory
        self.validator = validator
        self.undoJournal = undoJournal
        self.services = services
        self.audit = audit
        self.now = now
    }

    public var downloadsURL: URL { homeDirectory.appendingPathComponent("Downloads", isDirectory: true) }
    public var desktopURL: URL { homeDirectory.appendingPathComponent("Desktop", isDirectory: true) }

    /// Production wiring: the real home folder, approved folders from FilesystemPermissionManager,
    /// the shared undo journal, live services and the shared audit log.
    public static func live() -> AgentSkillContext {
        AgentSkillContext(
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser,
            validator: FolderAllowlistValidator(),
            undoJournal: .shared,
            services: .live,
            audit: { skill, arguments, succeeded in
                _ = await AuditLogger.shared.log(
                    tool: "skill:\(skill)",
                    args: arguments,
                    tier: .t1Reversible,
                    trustState: .trusted,
                    success: succeeded,
                    outcome: succeeded ? "success" : "failure"
                )
            },
            now: { Date() }
        )
    }
}

/// Outside effects a skill needs. Each closure wraps an existing Pearl tool or a local script.
/// Tests replace all of them, so no skill test reaches Notes, Mail, Calendar, Safari or TCC prompts.
public struct AgentSkillServices: Sendable {
    public var createNote: @Sendable (_ title: String, _ body: String) async throws -> String
    /// Creates a draft only. Nothing in this closure may send mail.
    public var createMailDraft: @Sendable (_ to: String, _ subject: String, _ body: String) async throws -> String
    public var addReminder: @Sendable (_ title: String) async throws -> String
    public var addCalendarEvent: @Sendable (_ title: String, _ start: String, _ end: String?) async throws -> String
    public var calendarToday: @Sendable () async throws -> String
    public var reminderList: @Sendable () async throws -> String
    /// nil when Mail is not running or the count cannot be read.
    public var unreadMailCount: @Sendable () async -> Int?
    public var batteryStatus: @Sendable () async throws -> String
    public var openSearchPage: @Sendable (_ url: String) async throws -> String
    public var readActiveTab: @Sendable () async throws -> String
    public var pdfText: @Sendable (_ url: URL) -> String?
    public var pause: @Sendable (_ seconds: Double) async -> Void

    public init(
        createNote: @escaping @Sendable (String, String) async throws -> String,
        createMailDraft: @escaping @Sendable (String, String, String) async throws -> String,
        addReminder: @escaping @Sendable (String) async throws -> String,
        addCalendarEvent: @escaping @Sendable (String, String, String?) async throws -> String,
        calendarToday: @escaping @Sendable () async throws -> String,
        reminderList: @escaping @Sendable () async throws -> String,
        unreadMailCount: @escaping @Sendable () async -> Int?,
        batteryStatus: @escaping @Sendable () async throws -> String,
        openSearchPage: @escaping @Sendable (String) async throws -> String,
        readActiveTab: @escaping @Sendable () async throws -> String,
        pdfText: @escaping @Sendable (URL) -> String?,
        pause: @escaping @Sendable (Double) async -> Void
    ) {
        self.createNote = createNote
        self.createMailDraft = createMailDraft
        self.addReminder = addReminder
        self.addCalendarEvent = addCalendarEvent
        self.calendarToday = calendarToday
        self.reminderList = reminderList
        self.unreadMailCount = unreadMailCount
        self.batteryStatus = batteryStatus
        self.openSearchPage = openSearchPage
        self.readActiveTab = readActiveTab
        self.pdfText = pdfText
        self.pause = pause
    }

    public static let live = AgentSkillServices(
        createNote: { title, body in try await AgentSkillServices.liveCreateNote(title: title, body: body) },
        createMailDraft: { to, subject, body in
            try AgentSkillServices.message(try await CreateMailDraftTool().execute(
                args: ["to": to, "subject": subject, "body": body], context: ToolExecutionContext()))
        },
        addReminder: { title in
            try AgentSkillServices.message(try await ReminderTool().execute(
                args: ["action": "create", "title": title], context: ToolExecutionContext()))
        },
        addCalendarEvent: { title, start, end in
            var args = ["title": title, "start_date": start]
            if let end { args["end_date"] = end }
            return try AgentSkillServices.message(try await CreateCalendarEventTool().execute(
                args: args, context: ToolExecutionContext()))
        },
        calendarToday: {
            try AgentSkillServices.message(try await ListCalendarEventsTool().execute(
                args: ["time_window": "today"], context: ToolExecutionContext()))
        },
        reminderList: {
            try AgentSkillServices.message(try await ReminderTool().execute(
                args: ["action": "list"], context: ToolExecutionContext()))
        },
        unreadMailCount: { await AgentSkillServices.liveUnreadMailCount() },
        batteryStatus: {
            try AgentSkillServices.message(try await BatteryTool().execute(args: [:], context: ToolExecutionContext()))
        },
        openSearchPage: { url in try AgentSkillServices.liveOpenInSafari(url) },
        readActiveTab: {
            try AgentSkillServices.message(try await ReadActiveTabTool().execute(args: [:], context: ToolExecutionContext()))
        },
        pdfText: { url in AgentSkillServices.livePDFText(url) },
        pause: { seconds in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        }
    )

    // MARK: - Live implementations

    static func message(_ result: ToolResult) throws -> String {
        guard result.success else { throw AgentSkillError.toolFailed(result.message) }
        return result.message
    }

    static func liveCreateNote(title: String, body: String) async throws -> String {
        let bodyHTML = SkillText.escapeHTML(body)
            .components(separatedBy: "\n")
            .map { "<div>\($0)</div>" }
            .joined()
        let html = "<div><b>\(SkillText.escapeHTML(title))</b></div>" + bodyHTML
        let script = """
        tell application "Notes"
            make new note at default account with properties {body: \(AppleScriptEscaper.quote(html))}
        end tell
        """
        guard let apple = NSAppleScript(source: script) else {
            throw AgentSkillError.toolFailed("Could not prepare the Notes script.")
        }
        var error: NSDictionary?
        apple.executeAndReturnError(&error)
        if let error {
            let reason = error[NSAppleScript.errorMessage] as? String ?? "unknown error"
            throw AgentSkillError.toolFailed("Notes did not create the note: \(reason)")
        }
        return "Created note '\(title)' in Notes."
    }

    /// Reads Mail's unread count only when Mail is already running, so this never launches Mail.
    static func liveUnreadMailCount() async -> Int? {
        let running = NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == "com.apple.mail" }
        guard running, let apple = NSAppleScript(source: "tell application \"Mail\" to return unread count of inbox") else {
            return nil
        }
        var error: NSDictionary?
        let result = apple.executeAndReturnError(&error)
        guard error == nil else { return nil }
        return Int(result.int32Value)
    }

    static func liveOpenInSafari(_ url: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", "Safari", url]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw AgentSkillError.toolFailed("Could not open Safari.")
        }
        return "Opened the search page in Safari."
    }

    /// Text of the first two pages of a PDF, read locally. Returns nil when the file is not a readable PDF.
    static func livePDFText(_ url: URL) -> String? {
        guard let document = PDFDocument(url: url) else { return nil }
        var text = ""
        for index in 0..<min(document.pageCount, 2) {
            text += document.page(at: index)?.string ?? ""
        }
        return text
    }
}

/// Small text helpers shared by skills.
enum SkillText {
    /// Collapses a tool's multi-line output into one spoken-friendly line.
    static func spoken(_ text: String, limit: Int = 400) -> String {
        let collapsed = text
            .split(whereSeparator: { $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "; ")
        if collapsed.isEmpty { return "nothing listed" }
        return collapsed.count > limit ? String(collapsed.prefix(limit)) + "..." : collapsed
    }

    static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

}

extension Dictionary where Key == String, Value == String {
    /// A trimmed, non-empty argument. Throws when it is missing, so skill bodies never see blanks.
    func value(_ key: String, skill: String) throws -> String {
        let trimmed = self[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            throw AgentSkillError.missingArgument(skill: skill, name: key)
        }
        return trimmed
    }

    /// A trimmed optional argument. Nil when absent or blank.
    func optionalValue(_ key: String) -> String? {
        let trimmed = self[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}
