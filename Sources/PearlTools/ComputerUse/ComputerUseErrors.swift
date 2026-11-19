import Foundation

public enum ComputerUseError: Error, LocalizedError, Sendable, Equatable {
    case accessibilityNotTrusted
    case snapshotUnavailable(String)
    case staleSnapshot(Int)
    case unknownElement(Int)
    case forbidden(String)
    case confirmationRequired(String)
    case invalidArgument(String)
    case eventFailed(String)
    case menuNotFound([String])
    case noSkillRunner

    public var errorDescription: String? {
        switch self {
        case .accessibilityNotTrusted:
            return "Pearl needs Accessibility permission to read and control other apps. Enable Pearl in System Settings > Privacy & Security > Accessibility."
        case .snapshotUnavailable(let reason):
            return "Could not read the screen: \(reason)"
        case .staleSnapshot(let id):
            if id == 0 {
                return "The app or window changed since the last observation. Observe the screen again before acting."
            }
            return "Element \(id) is from an older screen snapshot. Observe the screen again before acting."
        case .unknownElement(let id):
            return "No element with id \(id) in the current snapshot."
        case .forbidden(let reason):
            return "Refused by policy: \(reason)"
        case .confirmationRequired(let reason):
            return "Needs your confirmation: \(reason)"
        case .invalidArgument(let reason):
            return "Invalid action: \(reason)"
        case .eventFailed(let reason):
            return "Could not send input: \(reason)"
        case .menuNotFound(let path):
            return "Menu item not found: \(path.joined(separator: " > "))"
        case .noSkillRunner:
            return "No skill runner is configured for computer use."
        }
    }
}

/// Runs a named Pearl skill (recipe) and returns its textual result. Implemented by the app runtime.
public protocol SkillRunning: Sendable {
    func run(name: String, arguments: [String: String]) async throws -> String
    /// `userConfirmed` must be true only when the human approved this exact action.
    func run(name: String, arguments: [String: String], userConfirmed: Bool) async throws -> String
}
