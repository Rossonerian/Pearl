import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif
import os

private let fmLatencyLog = Logger(subsystem: "ai.pearl", category: "latency")

public struct FMStructuredIntent: Codable, Sendable {
    public let action: String
    public let parameter: String

    public init(action: String, parameter: String = "") {
        self.action = action
        self.parameter = parameter
    }
}

private struct FMToolCallPayload: Codable {
    let tool: String?
    let action: String?
    let parameter: String?
    let arguments: [String: String]?
    let steps: [FMPlanStepPayload]?
}

private struct FMPlanStepPayload: Codable {
    let tool: String?
    let action: String?
    let arguments: [String: String]?
    let parameter: String?
}

public enum AppleFMError: LocalizedError, Sendable {
    case unavailable(reason: String)
    case generationFailed(String)
    case escalationRequested
    case unsupportedFramework
    case timedOut(seconds: Double)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let reason):
            return "Apple Foundation Models unavailable on this system: \(reason)"
        case .generationFailed(let msg):
            return "Apple Foundation Models generation failed: \(msg)"
        case .escalationRequested:
            return "Task escalated to frontier model."
        case .unsupportedFramework:
            return "FoundationModels framework not supported on this OS version."
        case .timedOut(let seconds):
            return "On-device model timed out after \(Int(seconds)) s."
        }
    }
}

// MARK: - Pure helpers (unit-tested in LatencyTests)

/// Bounded LRU cache of conversational sessions keyed by session ID.
///
/// `take` removes the entry, so a session is never shared by two in-flight turns (FoundationModels
/// rejects concurrent responses on one session). A value is only handed back when its digest
/// (the base instructions) still matches the current request.
struct FMSessionCache<Value> {
    private struct Entry {
        let digest: String
        let value: Value
    }

    private var entries: [String: Entry] = [:]
    private var recency: [String] = []  // least recently stored first
    let capacity: Int

    init(capacity: Int = 8) {
        self.capacity = max(1, capacity)
    }

    var count: Int { entries.count }

    func contains(_ key: String) -> Bool { entries[key] != nil }

    /// Removes and returns the cached value when `key` exists and its digest matches.
    mutating func take(key: String, digest: String) -> Value? {
        guard let entry = entries[key], entry.digest == digest else { return nil }
        entries[key] = nil
        recency.removeAll { $0 == key }
        return entry.value
    }

    /// Stores (or replaces) a value, evicting the least recently stored entries beyond capacity.
    mutating func store(key: String, digest: String, value: Value) {
        entries[key] = Entry(digest: digest, value: value)
        recency.removeAll { $0 == key }
        recency.append(key)
        while entries.count > capacity, let oldest = recency.first {
            recency.removeFirst()
            entries[oldest] = nil
        }
    }

    mutating func remove(key: String) {
        entries[key] = nil
        recency.removeAll { $0 == key }
    }
}

/// One native tool as shown to the on-device intent pass: name plus terse signature.
struct FMToolEntry: Equatable, Sendable {
    let name: String
    /// e.g. `create_directory(path*, recursive)` where `*` marks a required argument.
    let signature: String
    /// Lowercased keywords derived from the tool and argument names only (descriptions are too noisy).
    let tokens: Set<String>

    init(signature: String) {
        let name = String(signature.prefix { $0 != "(" }).trimmingCharacters(in: .whitespaces)
        let argPart = signature.dropFirst(name.count).drop { $0 != "(" }.dropFirst().prefix { $0 != ")" }
        let argNames = argPart
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "*", with: "") }
            .filter { !$0.isEmpty }
        self.name = name
        self.signature = signature
        self.tokens = FMToolRelevance.tokenize(([name] + argNames).joined(separator: " "))
    }
}

enum FMToolRelevance {
    /// Maps common spoken words onto the tool vocabulary.
    static let synonyms: [String: String] = [
        "files": "file", "file": "file",
        "folder": "folder", "folders": "folder", "directory": "folder", "directories": "folder", "dir": "folder",
        "mute": "volume", "unmute": "volume", "volume": "volume", "sound": "volume", "louder": "volume", "quieter": "volume",
        "tasks": "task", "task": "task", "todo": "task", "todos": "task",
        "remind": "reminder", "reminder": "reminder",
        "screenshot": "screenshot", "screenshots": "screenshot", "screen": "screenshot",
        "application": "app", "app": "app",
        "delete": "trash", "remove": "trash", "trash": "trash",
        "quit": "close", "close": "close", "launch": "open", "open": "open",
        "find": "search", "search": "search",
        "battery": "battery", "rename": "rename", "move": "move", "copy": "copy", "undo": "undo",
        "complete": "complete", "create": "create", "list": "list"
    ]

    /// Tools that run a screen capture plus OCR. They are slow and privacy-sensitive, so they are offered
    /// to the model only when the utterance names the screen explicitly.
    static let screenReadTools: Set<String> = ["read_screen_text"]

    static let screenReadCues: [String] = [
        "on my screen", "on the screen", "on screen", "my screen", "this screen",
        "this window", "screen text", "read the screen", "read my screen"
    ]

    /// True when the utterance names the screen or window, or is a bare "read this" (which refers to the screen).
    static func isExplicitScreenRead(_ utterance: String) -> Bool {
        let lower = utterance.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "?!. "))
        if lower == "read this" || lower == "read this please" {
            return true
        }
        return screenReadCues.contains { lower.contains($0) }
    }

    static func tokenize(_ text: String) -> Set<String> {
        var out = Set<String>()
        for part in text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            let word = String(part)
            if let mapped = synonyms[word] {
                out.insert(mapped)
            } else if word.count >= 3 {
                out.insert(word)
            }
        }
        return out
    }

    /// Returns up to `limit` tools sharing at least one keyword with the utterance, best match first.
    /// An empty result means no tool is plausible, so the intent pass can be skipped entirely.
    static func topTools(for utterance: String, in entries: [FMToolEntry], limit: Int) -> [FMToolEntry] {
        guard limit > 0 else { return [] }
        let query = tokenize(utterance)
        guard !query.isEmpty else { return [] }
        let explicitScreen = isExplicitScreenRead(utterance)
        let eligible = entries.filter { !screenReadTools.contains($0.name) || explicitScreen }
        let scored: [(score: Int, index: Int, entry: FMToolEntry)] = eligible.enumerated().compactMap { idx, entry in
            let score = query.intersection(entry.tokens).count
            return score > 0 ? (score: score, index: idx, entry: entry) : nil
        }
        return scored
            .sorted { lhs, rhs in lhs.score != rhs.score ? lhs.score > rhs.score : lhs.index < rhs.index }
            .prefix(limit)
            .map(\.entry)
    }
}

/// Runs `operation` and fails with `AppleFMError.timedOut` if it has not finished within `seconds`.
func fmWithTimeout<T: Sendable>(
    seconds: Double,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            throw AppleFMError.timedOut(seconds: seconds)
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else {
            throw AppleFMError.timedOut(seconds: seconds)
        }
        return first
    }
}

private func latencyMs(since start: ContinuousClock.Instant) -> Int {
    let duration = ContinuousClock.now - start
    return Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
}

// MARK: - Provider

public final class AppleFMProvider: ModelProvider, @unchecked Sendable {
    public let name = "Apple FM"
    public let modelID = "SystemLanguageModel"
    public let isLocal = true
    public let maxAllowedTier = ToolTier.t3WorkspaceChanges

    // Test hook to simulate unavailability or failure for verification benchmarks
    public var isSimulatedUnavailable: Bool = false
    public var simulatedErrorReason: String? = nil

    static let defaultPersona = "You are Pearl, an intelligent, concise on-device voice assistant for Mac. Provide direct, helpful answers."
    static let intentToolLimit = 8
    static let conversationalTokenCap = 400
    static let intentTokenCap = 150
    /// Max characters of per-turn memory context prepended to a prompt.
    static let turnContextCharLimit = 1200

    /// Session cache digest: only the stable instructions. Per-turn context never changes it.
    static func sessionDigest(for context: ModelExecutionContext) -> String {
        context.systemPrompt ?? defaultPersona
    }

    /// Prepends capped per-turn context to the user utterance. Returns `prompt` unchanged when there is none.
    static func composeTurnPrompt(_ prompt: String, turnContext: String?) -> String {
        guard let turnContext else { return prompt }
        let trimmed = turnContext.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return prompt }
        let capped = trimmed.count > turnContextCharLimit
            ? String(trimmed.prefix(turnContextCharLimit))
            : trimmed
        return "Context:\n\(capped)\n\nUser: \(prompt)"
    }

    /// Used only when the CentralToolCatalog exposes nothing (e.g. early boot).
    static let fallbackToolSignatures: [String] = [
        "create_directory(path*, recursive, create_if_missing)",
        "list_directory(path*, recursive, limit, filter)",
        "search_files(query, folder, extension)",
        "copy_file(source*, destination*)",
        "move_file(source*, destination*, confirm)",
        "rename_file(source*, destination*, confirm)",
        "trash_file(path*, confirm)",
        "volume(level)",
        "battery()",
        "open_app(app*)",
        "close_app(app*)",
        "reminder(action, title, id)",
        "list_tasks(status)",
        "create_task(title*)",
        "complete_task(id*)",
        "undo()"
    ]

    /// Sessions reused across turns, keyed by `ModelExecutionContext.sessionID`.
    private let sessionLock = NSLock()
    private var sessionCache = FMSessionCache<LanguageModelSession>(capacity: 8)

    /// Tools the on-device model may see and propose (`localModelTools` in config.json).
    public let toolSelection: ToolSelection

    public init(toolSelection: ToolSelection = PearlConfig.load().localModelTools) {
        self.toolSelection = toolSelection
    }

    public var isAvailable: Bool {
        if isSimulatedUnavailable { return false }
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return SystemLanguageModel.default.availability == .available
        }
        #endif
        return false
    }

    /// Warms the on-device model assets so the first turn after launch or HUD open starts faster.
    /// Non-blocking; does nothing when the model is unavailable.
    public func prewarm() {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *), !isSimulatedUnavailable else { return }
        let model = SystemLanguageModel.default
        guard model.availability == .available else { return }
        LanguageModelSession(model: model, instructions: Self.defaultPersona).prewarm()
        #endif
    }

    public func generate(prompt: String, context: ModelExecutionContext = ModelExecutionContext()) async throws -> ModelResponse {
        if isSimulatedUnavailable {
            throw AppleFMError.unavailable(reason: simulatedErrorReason ?? "Simulated failure for benchmark")
        }
        if context.forceEscalation {
            throw AppleFMError.escalationRequested
        }

        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else {
            throw AppleFMError.unsupportedFramework
        }

        let model = SystemLanguageModel.default
        guard model.availability == .available else {
            throw AppleFMError.unavailable(reason: "SystemLanguageModel availability: \(model.availability)")
        }

        // 1. Intent pass, only when the keyword pre-check finds a plausible tool.
        //    Conversational turns with no tool keyword skip straight to step 2 (one generation).
        let toolEntries = buildToolEntries()
        let candidates = FMToolRelevance.topTools(for: prompt, in: toolEntries, limit: Self.intentToolLimit)
        if !candidates.isEmpty {
            let intentStart = ContinuousClock.now
            do {
                let intentSession = LanguageModelSession(model: model, instructions: Self.intentInstructions(for: candidates))
                let options = GenerationOptions(temperature: 0, maximumResponseTokens: Self.intentTokenCap)
                let res = try await intentSession.respond(to: prompt, options: options)
                // A call to a tool outside the selection is dropped; with none left the turn is conversational.
                let toolCalls = parseToolCalls(from: res.content).filter { toolSelection.permits($0.toolName) }
                fmLatencyLog.info("apple-fm intent pass \(latencyMs(since: intentStart), privacy: .public)ms candidates=\(candidates.count, privacy: .public)")
                if !toolCalls.isEmpty {
                    for call in toolCalls {
                        _ = try ToolTierEnforcer.validateToolCall(
                            call,
                            providerIsLocal: true,
                            trustState: context.trustState
                        )
                    }

                    let namesSummary = toolCalls.map(\.toolName).joined(separator: ", ")
                    let badge = HUDTurnBadge(
                        label: "",
                        provider: name,
                        modelID: modelID,
                        isLocal: true,
                        details: toolCalls.count == 1 ? "tool: \(namesSummary)" : "plan: \(toolCalls.count) steps"
                    )

                    return ModelResponse(
                        content: "Executing \(namesSummary)...",
                        toolCalls: toolCalls,
                        usage: nil,
                        providerName: name,
                        modelID: modelID,
                        isLocal: true,
                        badge: badge
                    )
                }
            } catch let tierError as ModelTierError {
                throw tierError
            } catch {
                // Fall through to conversational generation
            }
        } else {
            fmLatencyLog.info("apple-fm intent pass skipped (no tool keyword match)")
        }

        // 2. Conversational generation (session reused per sessionID when instructions are unchanged)
        let modelStart = ContinuousClock.now
        let options = GenerationOptions(
            temperature: context.temperature ?? 0.5,
            maximumResponseTokens: min(context.maxTokens ?? Self.conversationalTokenCap, Self.conversationalTokenCap)
        )
        let answer: (content: String, session: LanguageModelSession)
        do {
            answer = try await respondConversationally(model: model, prompt: prompt, context: context, options: options)
        } catch {
            throw AppleFMError.generationFailed(error.localizedDescription)
        }
        fmLatencyLog.info("apple-fm conversational \(latencyMs(since: modelStart), privacy: .public)ms")

        var tokenUsage: TokenUsage? = nil
        if #available(macOS 27.0, *) {
            let sessionUsage = answer.session.usage
            tokenUsage = TokenUsage(
                promptTokens: sessionUsage.input.totalTokenCount,
                completionTokens: sessionUsage.output.totalTokenCount
            )
        }

        let badge = HUDTurnBadge(
            label: "",
            provider: name,
            modelID: modelID,
            isLocal: true,
            details: tokenUsage != nil ? "\(tokenUsage!.totalTokens) tokens" : nil
        )

        return ModelResponse(
            content: answer.content,
            toolCalls: [],
            usage: tokenUsage,
            providerName: name,
            modelID: modelID,
            isLocal: true,
            badge: badge
        )

        #else
        throw AppleFMError.unsupportedFramework
        #endif
    }

    public func stream(prompt: String, context: ModelExecutionContext = ModelExecutionContext()) -> AsyncThrowingStream<String, Error> {
        return AsyncThrowingStream { continuation in
            Task {
                if self.isSimulatedUnavailable {
                    continuation.finish(throwing: AppleFMError.unavailable(reason: self.simulatedErrorReason ?? "Simulated failure for benchmark"))
                    return
                }

                #if canImport(FoundationModels)
                guard #available(macOS 26.0, *) else {
                    continuation.finish(throwing: AppleFMError.unsupportedFramework)
                    return
                }
                let model = SystemLanguageModel.default
                guard model.availability == .available else {
                    continuation.finish(throwing: AppleFMError.unavailable(reason: "SystemLanguageModel unavailable"))
                    return
                }
                let session = LanguageModelSession(model: model, instructions: context.systemPrompt)
                do {
                    let stream = session.streamResponse(to: Self.composeTurnPrompt(prompt, turnContext: context.turnContext))
                    var previousLength = 0
                    for try await snapshot in stream {
                        let current = snapshot.content
                        if current.count > previousLength {
                            let diffIndex = current.index(current.startIndex, offsetBy: previousLength)
                            let newChunk = String(current[diffIndex...])
                            continuation.yield(newChunk)
                            previousLength = current.count
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
                #else
                continuation.finish(throwing: AppleFMError.unsupportedFramework)
                #endif
            }
        }
    }

    // MARK: Conversational session handling

    #if canImport(FoundationModels)
    /// Returns the answer and the session that produced it. Reuses the cached session for `sessionID`
    /// when its base instructions match; resets it on context overflow and retries once with fresh history.
    @available(macOS 26.0, *)
    private func respondConversationally(
        model: SystemLanguageModel,
        prompt: String,
        context: ModelExecutionContext,
        options: GenerationOptions
    ) async throws -> (content: String, session: LanguageModelSession) {
        let base = Self.sessionDigest(for: context)
        let turnPrompt = Self.composeTurnPrompt(prompt, turnContext: context.turnContext)
        let key = context.sessionID

        let cached: LanguageModelSession? = key.flatMap { k in
            sessionLock.lock()
            defer { sessionLock.unlock() }
            return sessionCache.take(key: k, digest: base)
        }
        let session = cached ?? makeConversationalSession(model: model, base: base, history: context.conversationHistory)

        do {
            let content = try await collectResponse(session: session, prompt: turnPrompt, options: options, onPartial: context.onPartial)
            if let k = key { storeSession(session, key: k, digest: base) }
            return (content, session)
        } catch let error as LanguageModelSession.GenerationError {
            if case .exceededContextWindowSize = error {
                // Transcript outgrew the context window: start over with bounded history in the instructions.
                if let k = key { dropSession(key: k) }
                let fresh = makeConversationalSession(model: model, base: base, history: context.conversationHistory)
                let content = try await collectResponse(session: fresh, prompt: turnPrompt, options: options, onPartial: context.onPartial)
                if let k = key { storeSession(fresh, key: k, digest: base) }
                return (content, fresh)
            }
            if let k = key { dropSession(key: k) }
            throw error
        } catch {
            if let k = key { dropSession(key: k) }
            throw error
        }
    }

    @available(macOS 26.0, *)
    private func makeConversationalSession(
        model: SystemLanguageModel,
        base: String,
        history: [ConversationTurn]?
    ) -> LanguageModelSession {
        var instructions = base
        if let history, !history.isEmpty {
            let historyText = history.map { "User: \($0.cleanedInput)\nAssistant: \($0.assistantResponse)" }.joined(separator: "\n")
            instructions += "\n\nRecent conversation history:\n" + historyText
        }
        return LanguageModelSession(model: model, instructions: instructions)
    }

    @available(macOS 26.0, *)
    private func collectResponse(
        session: LanguageModelSession,
        prompt: String,
        options: GenerationOptions,
        onPartial: (@Sendable (String) -> Void)?
    ) async throws -> String {
        guard let onPartial else {
            return try await session.respond(to: prompt, options: options).content
        }
        var latest = ""
        for try await snapshot in session.streamResponse(to: prompt, options: options) {
            latest = snapshot.content
            onPartial(latest)
        }
        return latest
    }

    private func storeSession(_ session: LanguageModelSession, key: String, digest: String) {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        sessionCache.store(key: key, digest: digest, value: session)
    }

    private func dropSession(key: String) {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        sessionCache.remove(key: key)
    }
    #endif

    // MARK: Intent pass helpers

    private func buildToolEntries() -> [FMToolEntry] {
        Self.selectedEntries(allEntries(), selection: toolSelection)
    }

    static func selectedEntries(_ entries: [FMToolEntry], selection: ToolSelection) -> [FMToolEntry] {
        guard !selection.isUnrestricted else { return entries }
        return entries.filter { selection.permits($0.name) }
    }

    private func allEntries() -> [FMToolEntry] {
        let exposed = CentralToolCatalog.shared.exposedTools(for: .nativeAssistant)
        if exposed.isEmpty {
            return Self.fallbackToolSignatures.map { FMToolEntry(signature: $0) }
        }
        return exposed.map { tool in
            let meta = CentralToolCatalog.shared.metadata(for: tool.name)
            let descriptors = meta?.arguments ?? tool.argumentDescriptors
            let args = descriptors.map { desc in
                desc.isRequired ? "\(desc.name)*" : desc.name
            }.joined(separator: ", ")
            return FMToolEntry(signature: "\(tool.name)(\(args))")
        }
    }

    static func intentInstructions(for tools: [FMToolEntry]) -> String {
        let lines = tools.map { "- \($0.signature)" }.joined(separator: "\n")
        return """
        You are Pearl's local action resolver. Map the request to one of these native tools (* = required argument):
        \(lines)

        Respond ONLY with JSON, one of:
        {"tool": "<tool_name>", "arguments": {"arg": "value"}}
        {"steps": [{"tool": "<tool_name>", "arguments": {"arg": "value"}}]}
        {"tool": "none", "arguments": {}}
        """
    }

    private func parseToolCalls(from raw: String) -> [ModelToolCall] {
        guard let jsonSub = extractJSONSubstring(from: raw),
              let data = jsonSub.data(using: .utf8) else {
            return []
        }
        if let payload = try? JSONDecoder().decode(FMToolCallPayload.self, from: data) {
            if let steps = payload.steps, !steps.isEmpty {
                return steps.compactMap { step in
                    if let tool = step.tool?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !tool.isEmpty, tool.lowercased() != "none", tool.lowercased() != "unknown" {
                        return ModelToolCall(toolName: tool, arguments: step.arguments ?? [:])
                    }
                    if let action = step.action?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !action.isEmpty, action.lowercased() != "none", action.lowercased() != "unknown" {
                        return mapIntentToToolCall(action: action.lowercased(), parameter: step.parameter ?? "")
                    }
                    return nil
                }
            }
            if let tool = payload.tool?.trimmingCharacters(in: .whitespacesAndNewlines),
               !tool.isEmpty, tool.lowercased() != "none", tool.lowercased() != "unknown" {
                return [ModelToolCall(toolName: tool, arguments: payload.arguments ?? [:])]
            }
            if let action = payload.action?.trimmingCharacters(in: .whitespacesAndNewlines),
               !action.isEmpty, action.lowercased() != "none", action.lowercased() != "unknown" {
                if let args = payload.arguments, !args.isEmpty {
                    return [ModelToolCall(toolName: action, arguments: args)]
                }
                return [mapIntentToToolCall(action: action.lowercased(), parameter: payload.parameter ?? "")]
            }
        }
        if let legacy = parseIntentJSON(from: raw),
           legacy.action.lowercased() != "unknown",
           legacy.action.lowercased() != "none" {
            return [mapIntentToToolCall(action: legacy.action.lowercased(), parameter: legacy.parameter)]
        }
        return []
    }

    private func extractJSONSubstring(from raw: String) -> String? {
        var clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("```json") {
            clean = clean.replacingOccurrences(of: "```json", with: "").replacingOccurrences(of: "```", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        } else if clean.hasPrefix("```") {
            clean = clean.replacingOccurrences(of: "```", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let start = clean.firstIndex(of: "{"), let end = clean.lastIndex(of: "}") {
            return String(clean[start...end])
        }
        return nil
    }

    private func parseIntentJSON(from raw: String) -> FMStructuredIntent? {
        guard let jsonSub = extractJSONSubstring(from: raw),
              let data = jsonSub.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(FMStructuredIntent.self, from: data) else {
            return nil
        }
        return parsed
    }

    private func mapIntentToToolCall(action: String, parameter: String) -> ModelToolCall {
        let param = parameter.trimmingCharacters(in: .whitespacesAndNewlines)
        switch action {
        case "volume", "set_volume":
            return ModelToolCall(toolName: "volume", arguments: ["level": param.isEmpty ? "50" : param])
        case "battery", "get_battery":
            return ModelToolCall(toolName: "battery", arguments: [:])
        case "open_app", "launch_app":
            return ModelToolCall(toolName: "open_app", arguments: ["app": param])
        case "close_app", "quit_app":
            return ModelToolCall(toolName: "close_app", arguments: ["app": param])
        case "screenshot", "take_screenshot":
            return ModelToolCall(toolName: "screenshot", arguments: [:])
        case "trash_screenshots", "clean_screenshots":
            return ModelToolCall(toolName: "trash_screenshots", arguments: [:])
        case "reminder", "create_reminder":
            return ModelToolCall(toolName: "reminder", arguments: ["title": param])
        case "undo":
            return ModelToolCall(toolName: "undo", arguments: [:])
        case "list_tasks":
            return ModelToolCall(toolName: "list_tasks", arguments: ["status": param.isEmpty ? "pending" : param])
        case "create_task":
            return ModelToolCall(toolName: "create_task", arguments: ["title": param])
        case "complete_task":
            return ModelToolCall(toolName: "complete_task", arguments: ["id": param])
        case "delete_task":
            return ModelToolCall(toolName: "delete_task", arguments: ["id": param])
        default:
            return ModelToolCall(toolName: action, arguments: ["param": param])
        }
    }
}
