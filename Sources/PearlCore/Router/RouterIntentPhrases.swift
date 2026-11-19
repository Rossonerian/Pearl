import Foundation

/// Deterministic phrase parsers for the domains the main router delegates to: timers, reminders,
/// calendar ranges, disk and system facts, weather (no source, so an honest offer), and capability questions.
/// Every function is pure: it depends only on the utterance and the injected resolver, never on a model.
enum RouterIntentPhrases {

    // MARK: - Capability

    static let capabilityPhrases: Set<String> = [
        "what can you do", "what can pearl do", "what can you do for me", "what can you help with",
        "what can you help me with", "what can you help me do", "what do you do", "what are your capabilities",
        "what are you able to do", "list capabilities", "capabilities", "help", "help me",
        "how can you help", "how can you help me", "can you help", "can you help me", "can you do",
        "what can i ask you", "what can i ask", "what commands do you have", "what features do you have"
    ]

    static func capability(normalized text: String) -> ResolvedIntent? {
        guard capabilityPhrases.contains(text) else { return nil }
        return ResolvedIntent(toolName: "pearl_capabilities", arguments: [:], confidence: 1.0)
    }

    // MARK: - Timers

    private static let fillerWords: Set<String> = ["for", "of", "called", "named", "labeled", "labelled", "to", "saying", "that", "a", "an", "and"]

    /// Set, cancel, list and time-left requests for countdown timers. Requires the word "timer" or "countdown".
    static func timer(cleaned: String) -> ResolvedIntent? {
        let text = RelativeDateResolver.normalize(cleaned)
        guard RouterRegex.matches(#"\b(timers?|countdowns?)\b"#, in: text) else { return nil }
        // "remind me to set a timer" belongs to reminders, not timers.
        if RouterRegex.matches(#"^remind|\breminders?\b"#, in: text) { return nil }

        // Cancel: "cancel my timer", "delete all timers", "cancel the pasta timer", "stop timer".
        if let g = RouterRegex.groups(#"^(?:cancel|delete|clear|remove|stop|end|dismiss|kill|turn off)\s+(.*)$"#, in: text),
           let rest = g.first, RouterRegex.matches(#"\btimers?\b"#, in: rest) {
            let isAll = RouterRegex.matches(#"^(?:all|every|both)\b|\btimers\b"#, in: rest)
            var label = stripDeterminers(rest)
            if let labelled = RouterRegex.groups(#"^(.+?)\s+timers?$"#, in: label), let name = labelled.first {
                label = stripDeterminers(name)
            } else if let labelled = RouterRegex.groups(#"^timers?\s+(?:for|called|named|labeled|labelled)\s+(.+)$"#, in: label), let name = labelled.first {
                label = name
            } else {
                label = ""
            }
            if isAll { label = "" }
            return ResolvedIntent(
                toolName: "timer",
                arguments: ["action": "cancel", "label": label, "all": isAll ? "true" : "false"],
                confidence: 0.98
            )
        }

        // Time left and list: "how much time is left on my timer", "what timers do I have", "timers".
        let statusCue = RouterRegex.matches(#"\b(left|remaining|how long|how much|longer|time left)\b"#, in: text)
        let listCue = RouterRegex.matches(#"^(?:what|which)\s+timers?\b|^(?:list|show|check|read)\s+(?:me\s+)?(?:my\s+|the\s+|all\s+)?timers?$|^(?:my\s+)?timers?$"#, in: text)
        if (statusCue || listCue) && DurationPhrase.extract(text) == nil {
            return ResolvedIntent(toolName: "timer", arguments: ["action": "list"], confidence: 0.98)
        }

        // Set: strip the verb, then split the duration from the label.
        // Without a set verb the utterance must start with "timer" or carry its own duration ("5 minute timer").
        var rest = text
        var hasVerb = false
        if let g = RouterRegex.groups(#"^(?:please\s+)?(?:set|start|create|begin|make|add|run|give me|put on)\s+(?:a\s+|an\s+|the\s+|another\s+|new\s+)?(.*)$"#, in: text),
           let stripped = g.first {
            rest = stripped
            hasVerb = true
        }
        guard let parts = RouterRegex.groups(#"^(.*?)\b(?:timers?|countdowns?)\b(.*)$"#, in: rest), parts.count == 2 else {
            return nil
        }
        let leading = parts[0].trimmingCharacters(in: .whitespaces)
        if !hasVerb && !leading.isEmpty && DurationPhrase.extract(leading) == nil {
            return nil
        }
        let combined = parts[0] + " " + parts[1]
        var seconds = ""
        var label = ""
        if let extraction = DurationPhrase.extract(combined) {
            seconds = String(Int(extraction.seconds.rounded()))
            label = stripFiller(extraction.remainder)
        } else {
            label = stripFiller(combined)
        }
        if label.count > 60 { label = String(label.prefix(60)) }
        return ResolvedIntent(
            toolName: "timer",
            arguments: ["action": "set", "duration": seconds, "label": label],
            confidence: 0.98
        )
    }

    private static func stripDeterminers(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespaces)
        var changed = true
        while changed {
            changed = false
            if let g = RouterRegex.groups(#"^(?:my|the|that|this|a|an|all|every|both|any)\s+(.*)$"#, in: result), let next = g.first {
                result = next
                changed = true
            }
        }
        return result
    }

    private static func stripFiller(_ text: String) -> String {
        var words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        while let first = words.first, fillerWords.contains(first.lowercased()) {
            words.removeFirst()
        }
        return words.joined(separator: " ")
    }

    // MARK: - Reminders

    /// Reminder list, completion and creation. Creation accepts an optional due phrase ("tomorrow at 5pm",
    /// "in 2 hours"). Bare "remind me" returns a create intent with an empty title so the tool asks what to remind.
    static func reminder(cleaned: String, resolver: RelativeDateResolver) -> ResolvedIntent? {
        let text = RelativeDateResolver.normalize(cleaned)

        if let intent = reminderList(text: text, resolver: resolver) {
            return intent
        }

        for prefix in ["complete reminder ", "finish reminder ", "mark reminder "] where text.hasPrefix(prefix) {
            var rem = String(cleaned.trimmingCharacters(in: .whitespacesAndNewlines).dropFirst(prefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lowerRem = rem.lowercased()
            for suffix in [" as done", " done", " complete"] where lowerRem.hasSuffix(suffix) {
                rem = String(rem.dropLast(suffix.count))
                break
            }
            rem = rem.trimmingCharacters(in: CharacterSet(charactersIn: " \"'."))
            if !rem.isEmpty {
                return ResolvedIntent(toolName: "reminder", arguments: ["action": "complete", "title": rem], confidence: 0.96)
            }
        }

        if RouterRegex.matches(#"^(?:remind\s+me|set\s+(?:a\s+)?reminder|add\s+(?:a\s+)?reminder|create\s+(?:a\s+)?reminder|new\s+reminder|make\s+(?:a\s+)?reminder)(?:\s+(?:to|about|that))?$"#, in: text) {
            return ResolvedIntent(toolName: "reminder", arguments: ["action": "create", "title": ""], confidence: 0.9)
        }

        // "remind me in 10 minutes to stretch"
        if let g = RouterRegex.groups(#"^remind\s+me\s+in\s+(.+?)\s+to\s+(.+)$"#, in: cleaned), g.count == 2,
           let due = resolver.date(for: "in " + g[0]) {
            return createIntent(title: g[1], due: due, calendar: resolver.calendar)
        }

        let bodyPatterns = [
            #"^remind\s+me\s+(?:to|about|that)\s+(.+)$"#,
            #"^(?:create|add|new|set|make)\s+(?:a\s+|an\s+)?reminder\s+(?:to\s+|for\s+|about\s+)?(.+)$"#
        ]
        for pattern in bodyPatterns {
            guard let g = RouterRegex.groups(pattern, in: cleaned), let body = g.first else { continue }
            let trimmedBody = body.trimmingCharacters(in: CharacterSet(charactersIn: " \"'."))
            guard !trimmedBody.isEmpty else { continue }
            if let split = resolver.splitDueDate(from: trimmedBody) {
                return createIntent(title: split.title, due: split.due, calendar: resolver.calendar)
            }
            return ResolvedIntent(toolName: "reminder", arguments: ["action": "create", "title": trimmedBody], confidence: 0.95)
        }
        return nil
    }

    private static func createIntent(title: String, due: Date, calendar: Calendar) -> ResolvedIntent {
        ResolvedIntent(
            toolName: "reminder",
            arguments: [
                "action": "create",
                "title": title.trimmingCharacters(in: CharacterSet(charactersIn: " \"'.")),
                "due": RelativeDateResolver.toolString(due, calendar: calendar)
            ],
            confidence: 0.95
        )
    }

    private static func reminderList(text: String, resolver: RelativeDateResolver) -> ResolvedIntent? {
        let patterns = [
            #"^(?:what(?:'s| is| are)?|whats)\s+due(?:\s+(.+))?$"#,
            #"^(?:what|which)\s+reminders?\s+(?:do\s+i\s+have|are\s+(?:there|due)|have\s+i\s+got)\s*(.*)$"#,
            #"^do\s+i\s+have\s+(?:any\s+)?reminders?\s*(.*)$"#,
            #"^(?:show|list|read|give)\s+(?:me\s+)?(?:all\s+)?(?:my\s+|the\s+)?reminders?(?:\s+(?:for|due|on)\s+(.+))?$"#,
            #"^(?:my\s+)?reminders?(?:\s+(?:for|due|on)\s+(.+))?$"#
        ]
        for pattern in patterns {
            guard let g = RouterRegex.groups(pattern, in: text) else { continue }
            let phrase = (g.first ?? "").trimmingCharacters(in: .whitespaces)
            var arguments: [String: String] = ["action": "list"]
            if !phrase.isEmpty {
                guard let window = resolver.window(for: phrase) else { return nil }
                arguments["window"] = window.label
            }
            return ResolvedIntent(toolName: "reminder", arguments: arguments, confidence: 1.0)
        }
        return nil
    }

    // MARK: - Calendar

    /// "what's on my calendar today", "my schedule tomorrow", "meetings this week", "do I have meetings friday".
    static func calendar(normalized text: String, resolver: RelativeDateResolver) -> ResolvedIntent? {
        let patterns = [
            #"^(?:what(?:'s| is| are)?|whats)\s+(?:on\s+)?(?:my\s+)?(?:calendar|schedule|agenda)(?:\s+(?:for|on|look like))?\s*(.*)$"#,
            #"^(?:what|which)\s+(?:meetings|events|appointments)\s+do\s+i\s+have\s*(.*)$"#,
            #"^(?:my\s+)?(?:schedule|agenda|calendar)(?:\s+(?:for|on))?\s*(.*)$"#,
            #"^(?:list|show)\s+(?:me\s+)?(?:my\s+)?(?:meetings|events|appointments|calendar(?:\s+events)?)(?:\s+(?:for|on))?\s*(.*)$"#,
            #"^(?:meetings|events|appointments)(?:\s+(?:for|on))?\s*(.*)$"#,
            #"^do\s+i\s+have\s+(?:any\s+)?(?:meetings|events|appointments)(?:\s+(?:on|for)\s+my\s+calendar)?\s*(.*)$"#
        ]
        for pattern in patterns {
            guard let g = RouterRegex.groups(pattern, in: text) else { continue }
            var phrase = (g.first ?? "").trimmingCharacters(in: .whitespaces)
            if phrase.isEmpty { phrase = "today" }
            guard let window = resolver.window(for: phrase) else { return nil }
            return ResolvedIntent(
                toolName: "list_calendar_events",
                arguments: [
                    "time_window": window.label,
                    "start_date": RelativeDateResolver.toolString(window.start, calendar: resolver.calendar),
                    "end_date": RelativeDateResolver.toolString(window.end, calendar: resolver.calendar)
                ],
                confidence: 0.98
            )
        }
        return nil
    }

    // MARK: - Disk and system facts

    private static let diskPhrases = [
        "disk space", "storage left", "storage space", "free space", "space left on", "how much storage",
        "disk usage", "hard drive space", "how full is my disk", "how much space is left", "how much free space",
        "space is left"
    ]

    private static let systemPhrases = [
        "system info", "system information", "about this mac", "what mac do i have", "what mac is this",
        "what chip", "which chip", "what processor", "how much ram", "how much memory", "what macos",
        "which macos", "what version of macos", "what version of mac os", "macos version", "os version",
        "uptime", "how long has my mac been on", "mac specs", "specs of my mac", "what are my specs"
    ]

    static func system(normalized text: String) -> ResolvedIntent? {
        if diskPhrases.contains(where: { text.contains($0) }) {
            return ResolvedIntent(toolName: "disk_space", arguments: [:], confidence: 1.0)
        }
        if systemPhrases.contains(where: { text.contains($0) }) {
            return ResolvedIntent(toolName: "system_info", arguments: [:], confidence: 1.0)
        }
        return nil
    }

    // MARK: - Weather

    private static let weatherPhrases = [
        "weather", "forecast", "will it rain", "is it going to rain", "is it raining", "going to rain",
        "temperature outside", "how hot is it", "how cold is it"
    ]

    /// Pearl has no weather source. The tool answers honestly and offers to open the Weather app.
    static func weather(normalized text: String) -> ResolvedIntent? {
        guard weatherPhrases.contains(where: { text.contains($0) }) else { return nil }
        return ResolvedIntent(toolName: "weather", arguments: [:], confidence: 1.0)
    }
}
