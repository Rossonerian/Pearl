import Foundation
import PearlCore

public enum AgentSkillError: Error, LocalizedError, Sendable, Equatable {
    case unknownSkill(String)
    case missingArgument(skill: String, name: String)
    case invalidArgument(skill: String, name: String, reason: String)
    case confirmationRequired(String)
    case refused(String)
    case toolFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unknownSkill(let name):
            return "There is no skill named '\(name)'."
        case .missingArgument(let skill, let name):
            return "Skill '\(skill)' needs a value for '\(name)'."
        case .invalidArgument(let skill, let name, let reason):
            return "Skill '\(skill)' argument '\(name)' \(reason)."
        case .confirmationRequired(let reason):
            return "Needs your confirmation: \(reason)"
        case .refused(let reason):
            return "Refused: \(reason)"
        case .toolFailed(let reason):
            return reason
        }
    }
}

/// Registry and runner for Pearl agent skills. Validates arguments, refuses unknown skills and
/// enforces each skill's declared risk. Conforms to `SkillRunning` so computer use can call it.
public final class AgentSkillCatalog: SkillRunning {
    public static let shared = AgentSkillCatalog(context: .live())

    /// The ten first skills. `empty_trash` is deliberately absent because it is irreversible.
    public static let builtInSkills: [AgentSkill] = FileSkills.all + AppSkills.all

    /// Largest accepted value for one argument, in characters.
    static let maxArgumentLength = 4_000

    public let skills: [AgentSkill]
    private let context: AgentSkillContext
    private let index: [String: AgentSkill]

    public init(skills: [AgentSkill] = AgentSkillCatalog.builtInSkills, context: AgentSkillContext) {
        self.skills = skills
        self.context = context
        var map: [String: AgentSkill] = [:]
        for skill in skills {
            assert(map[skill.name] == nil, "Duplicate skill name \(skill.name)")
            map[skill.name] = skill
        }
        self.index = map
    }

    /// Name and model-facing description for each skill, for the brain's prompt.
    public var hints: [(name: String, description: String)] {
        skills.map { (name: $0.name, description: $0.description) }
    }

    /// True when a skill with this exact name is registered.
    public func hasSkill(_ name: String) -> Bool {
        index[name] != nil
    }

    /// Declared risk for a skill name. Unknown names return `.confirm` (fail closed).
    /// `ActionRiskClassifier` should call this for `.runSkill` actions instead of the name-only check.
    public func risk(of name: String) -> ActionRisk {
        index[name]?.risk ?? .confirm
    }

    /// Unconfirmed entry point. Confirm-risk skills are refused here because no confirmation is passed.
    public func run(name: String, arguments: [String: String]) async throws -> String {
        try await run(name: name, arguments: arguments, userConfirmed: false)
    }

    /// Runs a skill. `userConfirmed` is true only after the human approved this exact action.
    public func run(name: String, arguments: [String: String], userConfirmed: Bool) async throws -> String {
        guard let skill = index[name] else {
            throw AgentSkillError.unknownSkill(name)
        }
        let validated = try Self.validate(skill, arguments)
        switch skill.risk {
        case .safe:
            break
        case .confirm:
            guard userConfirmed else {
                throw AgentSkillError.confirmationRequired("'\(name)' needs your approval before it runs.")
            }
        case .forbidden:
            throw AgentSkillError.refused("'\(name)' is never allowed.")
        }
        do {
            let output = try await skill.run(validated, context)
            await context.audit(name, validated, true)
            return output
        } catch {
            await context.audit(name, validated, false)
            throw error
        }
    }

    /// Checks required values, allowed values and length, and drops undeclared arguments.
    public static func validate(_ skill: AgentSkill, _ arguments: [String: String]) throws -> [String: String] {
        var result: [String: String] = [:]
        for parameter in skill.parameters {
            let raw = arguments[parameter.name]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if raw.isEmpty {
                if parameter.required {
                    throw AgentSkillError.missingArgument(skill: skill.name, name: parameter.name)
                }
                continue
            }
            if raw.count > maxArgumentLength {
                throw AgentSkillError.invalidArgument(skill: skill.name, name: parameter.name, reason: "is longer than \(maxArgumentLength) characters")
            }
            if let allowed = parameter.allowedValues, !allowed.contains(raw) {
                throw AgentSkillError.invalidArgument(skill: skill.name, name: parameter.name, reason: "must be one of \(allowed.joined(separator: ", "))")
            }
            result[parameter.name] = raw
        }
        return result
    }
}
