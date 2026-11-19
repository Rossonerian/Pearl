import Foundation

/// Decides whether an utterance is a multi-step device task for the agent rather than a chat question or a
/// single deterministic command that the router already handles.
///
/// Pure and side-effect free, so it can be tested without the app. When in doubt it returns false: a missed agent
/// task falls back to the normal chat pipeline, while a wrong agent start would act on the screen.
public enum AgentIntentDetector {
    /// Utterances that start with one of these always start an agent run.
    static let explicitPrefixes = ["do it:", "take over", "agent:", "go ahead and"]

    /// Polite or addressing words stripped from the front before the intent check.
    static let politePrefixes = [
        "please ", "can you ", "could you ", "would you ", "will you ", "hey pearl ", "pearl ",
        "i want you to ", "i need you to "
    ]

    /// A leading word of one of these means a question or a request for explanation, never an agent task.
    static let questionWords: Set<String> = [
        "what", "what's", "whats", "who", "whom", "whose", "when", "where", "why", "how", "which",
        "is", "are", "am", "was", "were", "does", "did", "should", "do", "don't", "dont",
        "explain", "tell", "define", "describe", "summarize", "summarise", "translate", "hi", "hello", "thanks"
    ]

    /// Single-command domains the deterministic router already handles.
    static let deterministicWords: Set<String> = [
        "volume", "mute", "unmute", "battery", "brightness", "timer", "timers",
        "reminder", "reminders", "remind", "alarm", "alarms"
    ]

    /// Verbs that describe an action on the device.
    static let actionVerbs: Set<String> = [
        "open", "close", "launch", "quit", "go", "navigate", "switch",
        "clean", "organize", "organise", "sort", "move", "rename", "create", "make",
        "delete", "remove", "fill", "reply", "respond", "draft", "write", "send", "email",
        "forward", "attach", "download", "upload", "copy", "paste", "save", "file", "archive",
        "find", "mark", "select", "click", "press", "type", "add", "search", "star", "share",
        "print", "export", "import", "scroll", "drag", "empty", "backup", "sync"
    ]

    /// Verbs that only name a place. A lone one ("open Notes") is a single deterministic command.
    static let navigationVerbs: Set<String> = ["open", "launch", "close", "quit", "go", "navigate", "switch"]

    /// Nouns that name files, UI or places on this Mac.
    static let deviceContexts: Set<String> = [
        "file", "files", "folder", "folders", "downloads", "desktop", "documents", "form", "forms",
        "finder", "mail", "email", "emails", "inbox", "calendar", "photos", "screenshots", "attachments",
        "window", "windows", "tab", "tabs", "page", "website", "site", "web", "browser", "menu", "app", "apps",
        "message", "messages", "reply", "replies", "contact", "contacts", "invoice", "invoices",
        "receipt", "receipts", "spreadsheet", "notes", "safari", "pages", "numbers", "keynote",
        "chrome", "trash", "folder's"
    ]

    /// Words that make an action apply to many items at once.
    static let bulkWords: Set<String> = ["all", "every", "everything", "these", "those"]

    public static func isAgentTask(_ utterance: String) -> Bool {
        let raw = utterance.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return false }

        // 1. Explicit triggers always win.
        if explicitPrefixes.contains(where: { raw.hasPrefix($0) }) { return true }

        // 2. Questions are chat.
        if raw.hasSuffix("?") { return false }

        // 3. Strip addressing words, then tokenize.
        var body = raw.replacingOccurrences(of: ",", with: " ")
        var stripped = true
        while stripped {
            stripped = false
            for prefix in politePrefixes where body.hasPrefix(prefix) {
                body = String(body.dropFirst(prefix.count))
                stripped = true
            }
        }
        let tokens = words(in: body)
        guard let first = tokens.first else { return false }

        // 4. Question and explanation openers.
        if questionWords.contains(first) { return false }

        let tokenSet = Set(tokens)
        let connective = tokenSet.contains("and") || tokenSet.contains("then")
        let verbs = tokenSet.intersection(actionVerbs)
        let bulk = !tokenSet.isDisjoint(with: bulkWords)

        // 5. Single deterministic commands (volume, battery, timers, reminders) stay with the router.
        if !tokenSet.isDisjoint(with: deterministicWords) && !connective { return false }

        // 6. A lone "open X" / "go to X" is one deterministic step, unless it covers many items.
        if navigationVerbs.contains(first), verbs.count <= 1, !connective, !bulk { return false }

        // 7. Chained steps: "open Notes and write...", "go to X and search...".
        if connective && (verbs.count >= 2 || (navigationVerbs.contains(first) && !verbs.isEmpty)) { return true }

        // 8. Named task shapes.
        if body.hasPrefix("reply to ") || body.hasPrefix("respond to ") { return true }
        if tokenSet.contains("organize") || tokenSet.contains("organise") { return true }
        if first == "in", !verbs.isEmpty, tokens.count >= 4 { return true }

        // 9. A device action on device things: "clean up my Downloads", "rename these files", "create a folder".
        if actionVerbs.contains(first) {
            if !tokenSet.isDisjoint(with: deviceContexts) { return true }
            if bulk { return true }
        }

        return false
    }

    /// Lowercased word tokens. Apostrophes stay inside words so "what's" remains one token.
    static func words(in text: String) -> [String] {
        text.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") }).map { String($0) }
    }
}
