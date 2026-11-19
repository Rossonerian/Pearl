import Foundation

/// The class of failure behind a reply. Each cause maps to one plain sentence that says what went wrong and what to do next.
public enum ErrorCause: Sendable, Equatable {
    case permissionDenied(app: String)
    case notRegistered(tool: String)
    case timeout(tool: String)
    case invalidArguments(tool: String)
    case outsideApprovedFolders
    case auditUnavailable
    case modelUnavailable
    case unknown(tool: String)
}

/// Central wording for failures. Replies name the cause and a next step instead of a vague "failed".
public enum ErrorPhrasebook {

    /// Maps a tool's error code (and name, for permission subjects) to a cause. Returns nil when the
    /// message should be kept as-is, because it is already specific (policy denials, confirmations).
    public static func cause(for code: PearlToolErrorCode?, toolName: String) -> ErrorCause? {
        switch code {
        case .permissionDenied, .macOSAuthorizationUnavailable:
            guard let app = appName(forTool: toolName) else { return nil }
            return .permissionDenied(app: app)
        case .toolNotRegistered, .toolNotImplemented:
            return .notRegistered(tool: toolName)
        case .executionTimeout:
            return .timeout(tool: toolName)
        case .invalidArguments:
            return .invalidArguments(tool: toolName)
        case .outsideApprovedFolders:
            return .outsideApprovedFolders
        default:
            return nil
        }
    }

    /// Plain-language reply for a failed tool result, or the original message when it is already specific.
    public static func message(for result: ToolResult, toolName: String) -> String {
        if result.message.hasPrefix("Audit log unavailable") {
            return phrase(for: .auditUnavailable)
        }
        // Confirmations and policy denials already say what happened and what to do; keep them as written.
        let lower = result.message.lowercased()
        if lower.contains("confirmation required") || lower.contains("denied by security policy") {
            return result.message
        }
        if let cause = cause(for: result.errorCode, toolName: toolName) {
            return phrase(for: cause)
        }
        return result.message
    }

    /// Plain-language reply for an error thrown while running a tool.
    public static func message(forThrown error: Error, toolName: String) -> String {
        if let toolError = error as? ModelToolExecutionError {
            switch toolError {
            case .toolNotFound:
                return phrase(for: .notRegistered(tool: toolName))
            case .executionTimeout:
                return phrase(for: .timeout(tool: toolName))
            case .argumentValidationFailed:
                return phrase(for: .invalidArguments(tool: toolName))
            default:
                break
            }
        }
        return phrase(for: .unknown(tool: toolName))
    }

    public static func phrase(for cause: ErrorCause) -> String {
        switch cause {
        case .permissionDenied(let app):
            return "I couldn't read \(app) \u{2014} Pearl needs \(app) access in System Settings \u{203A} Privacy & Security \u{203A} \(pane(forApp: app))."
        case .notRegistered(let tool):
            return "I couldn't run '\(tool)' because it isn't available in this build of Pearl."
        case .timeout(let tool):
            return "'\(tool)' timed out. Pearl's on-device model or the app may be busy, so try again in a moment."
        case .invalidArguments(let tool):
            return "I need a little more detail for '\(tool)'. Try adding a name, date or time."
        case .outsideApprovedFolders:
            return "That location is outside your approved folders (Desktop, Documents, Downloads, Projects). Give a path inside one of them."
        case .auditUnavailable:
            return "I couldn't write to the audit log, so I refused that high-risk action. Check that Pearl can write to its storage folder, then try again."
        case .modelUnavailable:
            return "The on-device model isn't responding right now. Try again in a moment."
        case .unknown(let tool):
            return "'\(tool)' failed unexpectedly. Try again, and check Pearl's log if it keeps happening."
        }
    }

    /// The app a tool needs access to, for permission messages. Nil for tools with no macOS app dependency.
    public static func appName(forTool toolName: String) -> String? {
        let name = toolName.lowercased()
        if name.contains("calendar") { return "Calendar" }
        if name.contains("reminder") { return "Reminders" }
        if name.contains("contact") { return "Contacts" }
        if name.contains("screen") && name.contains("text") { return "Accessibility" }
        if name.contains("accessibility") { return "Accessibility" }
        return nil
    }

    private static func pane(forApp app: String) -> String {
        switch app {
        case "Calendar": return "Calendars"
        case "Reminders": return "Reminders"
        case "Contacts": return "Contacts"
        case "Accessibility": return "Accessibility"
        default: return "Automation"
        }
    }
}
