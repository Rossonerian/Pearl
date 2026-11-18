import Foundation

public struct ModelToolCall: Sendable, Codable, Equatable {
    public let id: String
    public let toolName: String
    public let arguments: [String: String]
    
    public init(id: String = UUID().uuidString, toolName: String, arguments: [String: String]) {
        self.id = id
        self.toolName = toolName
        self.arguments = arguments
    }
}

public struct TokenUsage: Sendable, Codable, Equatable {
    public let promptTokens: Int
    public let completionTokens: Int
    public var totalTokens: Int { promptTokens + completionTokens }
    
    public init(promptTokens: Int, completionTokens: Int) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
    }
}

public struct HUDTurnBadge: Sendable, Equatable, Codable {
    public let label: String
    public let provider: String
    public let modelID: String
    public let isLocal: Bool
    public let details: String?
    
    public init(
        label: String,
        provider: String,
        modelID: String,
        isLocal: Bool,
        details: String? = nil
    ) {
        self.label = label
        self.provider = provider
        self.modelID = modelID
        self.isLocal = isLocal
        self.details = details
    }
}

public struct ModelResponse: Sendable {
    public let content: String
    public let toolCalls: [ModelToolCall]
    public let usage: TokenUsage?
    public let providerName: String
    public let modelID: String
    public let isLocal: Bool
    public let badge: HUDTurnBadge
    
    public init(
        content: String,
        toolCalls: [ModelToolCall] = [],
        usage: TokenUsage? = nil,
        providerName: String,
        modelID: String,
        isLocal: Bool,
        badge: HUDTurnBadge? = nil
    ) {
        self.content = content
        self.toolCalls = toolCalls
        self.usage = usage
        self.providerName = providerName
        self.modelID = modelID
        self.isLocal = isLocal
        self.badge = badge ?? HUDTurnBadge(
            label: isLocal ? "" : "cloud · \(providerName)",
            provider: providerName,
            modelID: modelID,
            isLocal: isLocal
        )
    }
}

public typealias ModelContext = ModelExecutionContext

public struct ModelExecutionContext: Sendable {
    public let systemPrompt: String?
    public let maxTokens: Int?
    public let temperature: Double?
    public let trustState: TrustLevel
    public let forceEscalation: Bool
    public let conversationHistory: [ConversationTurn]?
    /// Session identifier used by providers to reuse per-conversation model sessions (nil disables reuse).
    public let sessionID: String?
    /// Receives the accumulated text while a conversational answer streams (providers that support it).
    public let onPartial: (@Sendable (String) -> Void)?
    /// Volatile per-turn context (e.g. retrieved memories). Kept out of `systemPrompt` so stable
    /// instructions stay identical across turns and sessions can be reused. Providers that take a
    /// single system string must fold this in themselves.
    public let turnContext: String?

    public init(
        systemPrompt: String? = nil,
        maxTokens: Int? = nil,
        temperature: Double? = nil,
        trustState: TrustLevel = .trusted,
        forceEscalation: Bool = false,
        conversationHistory: [ConversationTurn]? = nil,
        sessionID: String? = nil,
        onPartial: (@Sendable (String) -> Void)? = nil,
        turnContext: String? = nil
    ) {
        self.systemPrompt = systemPrompt
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.trustState = trustState
        self.forceEscalation = forceEscalation
        self.conversationHistory = conversationHistory
        self.sessionID = sessionID
        self.onPartial = onPartial
        self.turnContext = turnContext
    }
}

public enum ModelTierError: LocalizedError, Sendable, Equatable {
    case localModelTierViolation(tool: String, tier: ToolTier)
    case toolNotFound(String)
    case escalationRequired(tool: String, tier: ToolTier)
    
    public var errorDescription: String? {
        switch self {
        case .localModelTierViolation(let tool, let tier):
            return "Security violation: On-device local model is restricted to T0-T2 tools, but attempted to execute \(tool) (\(tier)). Escalation or user confirmation required."
        case .toolNotFound(let name):
            return "Tool '\(name)' not found in registry."
        case .escalationRequired(let tool, let tier):
            return "Action \(tool) requires frontier model escalation (Tier \(tier))."
        }
    }
}

public struct ToolTierEnforcer {
    /// Verifies that local models respect tool-tier boundaries while allowing clean trusted T0-T3 actions.
    /// The model NEVER picks its own tier: the registered tool's tier from ToolRegistry/CentralToolCatalog is strictly used.
    public static func validateToolCall(
        _ toolCall: ModelToolCall,
        providerIsLocal: Bool,
        registry: ToolRegistry = .shared,
        trustState: TrustLevel = .trusted,
        taintState: TaintState = .clean
    ) throws -> any PearlTool {
        let resolvedTool = registry.tool(named: toolCall.toolName) ??
            (registry === ToolRegistry.shared ? CentralToolCatalog.shared.tool(named: toolCall.toolName) : nil)
        guard let tool = resolvedTool else {
            throw ModelTierError.toolNotFound(toolCall.toolName)
        }
        
        if providerIsLocal {
            if tool.tier >= .t4ExternalSideEffects {
                throw ModelTierError.escalationRequired(tool: tool.name, tier: tool.tier)
            }
            if (trustState == .untrusted || taintState.isTainted) && tool.tier >= .t3WorkspaceChanges {
                throw ModelTierError.localModelTierViolation(tool: tool.name, tier: tool.tier)
            }
        }
        
        return tool
    }
}

public protocol ModelProvider: Sendable {
    var name: String { get }
    var modelID: String { get }
    var isLocal: Bool { get }
    var maxAllowedTier: ToolTier { get }
    
    func generate(prompt: String, context: ModelExecutionContext) async throws -> ModelResponse
    func stream(prompt: String, context: ModelExecutionContext) -> AsyncThrowingStream<String, Error>
}
