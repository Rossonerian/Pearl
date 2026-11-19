import Foundation
import PearlCore

/// Builds the "what can you do" answer. Categories and example phrases are a fixed table, but a category is
/// only shown when at least one of its tools (or built-in intents) is actually registered, so the answer
/// never lists something Pearl cannot do and never depends on a model.
public enum CapabilityAnswer {
    public struct Example: Sendable, Equatable {
        /// Registered tool name, or a built-in intent name such as `local_time`.
        public let tool: String
        public let phrase: String
    }

    public struct Category: Sendable, Equatable {
        public let title: String
        public let examples: [Example]
    }

    public static let builtInIntents: Set<String> = ["local_time", "clarify_destination"]

    public static let categories: [Category] = [
        Category(title: "Timers", examples: [
            Example(tool: "timer", phrase: "set a timer for 10 minutes"),
            Example(tool: "timer", phrase: "how much time is left on my timer")
        ]),
        Category(title: "Reminders and calendar", examples: [
            Example(tool: "reminder", phrase: "remind me to call mom tomorrow at 5pm"),
            Example(tool: "list_calendar_events", phrase: "what's on my calendar tomorrow")
        ]),
        Category(title: "Mac status", examples: [
            Example(tool: "battery", phrase: "check battery"),
            Example(tool: "disk_space", phrase: "how much disk space is left"),
            Example(tool: "system_info", phrase: "what chip is in my Mac")
        ]),
        Category(title: "Volume and screen", examples: [
            Example(tool: "volume", phrase: "set volume to 40"),
            Example(tool: "screenshot", phrase: "take a screenshot"),
            Example(tool: "read_screen_text", phrase: "read my screen")
        ]),
        Category(title: "Apps and windows", examples: [
            Example(tool: "open_app", phrase: "open Safari"),
            Example(tool: "close_app", phrase: "quit Notes"),
            Example(tool: "list_windows", phrase: "list windows")
        ]),
        Category(title: "Files and folders", examples: [
            Example(tool: "list_directory", phrase: "list my Downloads"),
            Example(tool: "search_files", phrase: "find PDF files in Documents"),
            Example(tool: "create_directory", phrase: "create a folder called Research on my Desktop")
        ]),
        Category(title: "Clipboard", examples: [
            Example(tool: "read_clipboard", phrase: "what's in my clipboard")
        ]),
        Category(title: "Browser", examples: [
            Example(tool: "list_browser_tabs", phrase: "what tabs are open")
        ]),
        Category(title: "Git", examples: [
            Example(tool: "git", phrase: "git status")
        ]),
        Category(title: "Tasks", examples: [
            Example(tool: "list_tasks", phrase: "list tasks"),
            Example(tool: "create_task", phrase: "add task buy milk")
        ]),
        Category(title: "Notes", examples: [
            Example(tool: "vault_list", phrase: "list vault notes"),
            Example(tool: "vault_search", phrase: "search my vault for project ideas")
        ]),
        Category(title: "Research", examples: [
            Example(tool: "subbot_run", phrase: "research standing desks")
        ]),
        Category(title: "Time", examples: [
            Example(tool: "local_time", phrase: "what time is it in Tokyo")
        ]),
        Category(title: "Weather", examples: [
            Example(tool: "weather", phrase: "what's the weather")
        ]),
        Category(title: "Undo", examples: [
            Example(tool: "undo", phrase: "undo that")
        ])
    ]

    /// Full answer. `availableTools` is the set of registered tool names (from `CentralToolCatalog`).
    public static func build(availableTools: Set<String>, skillCount: Int = 0, skillExamples: [String] = []) -> String {
        let available = availableTools.union(builtInIntents).map { $0.lowercased() }
        let availableSet = Set(available)

        var lines: [String] = []
        for category in categories {
            let usable = category.examples.filter { availableSet.contains($0.tool.lowercased()) }
            guard !usable.isEmpty else { continue }
            let phrases = usable.prefix(2).map { "\"\($0.phrase)\"" }.joined(separator: ", ")
            lines.append("- \(category.title): \(phrases)")
        }
        if skillCount > 0 {
            let examples = skillExamples.prefix(2).map { "\"\($0)\"" }
            let suffix = examples.isEmpty ? "" : ", for example \(examples.joined(separator: " or "))"
            lines.append("- Saved skills: \(skillCount) you can run by name\(suffix)")
        }

        guard !lines.isEmpty else {
            return "I don't have any tools loaded yet, so I can't do much right now."
        }
        return "Here is what I can do on this Mac:\n" + lines.joined(separator: "\n") + "\nAsk for any of these in plain words."
    }
}

/// `pearl_capabilities` tool. Answers from the live catalog and skill store.
public final class PearlCapabilitiesTool: PearlTool {
    public let name = "pearl_capabilities"
    public let description = "Lists what Pearl can do, generated from the registered tools and saved skills"
    public let tier = ToolTier.t0Observe
    public let requiredTCC: [TCCService] = []
    public let isReversible = true

    public init() {}

    public func execute(args: [String: String], context: ToolExecutionContext) async throws -> ToolResult {
        let tools = Set(CentralToolCatalog.shared.allToolNames())
        await SkillEngine.shared.ensureSeeded()
        let skills = await SkillEngine.shared.loadSkills()
        let message = CapabilityAnswer.build(
            availableTools: tools,
            skillCount: skills.count,
            skillExamples: skills.prefix(2).map { $0.trigger }
        )
        return ToolResult(success: true, message: message, errorCode: .completed)
    }
}
