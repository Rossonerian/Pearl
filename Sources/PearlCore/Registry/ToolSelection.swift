import Foundation

/// Which native tools the on-device model may see and propose.
///
/// `allow == nil` offers every tool; an `allow` list offers only the names in it (an empty list offers none).
/// `exclude` always wins. A selector is an exact tool name, or `*` for every tool. A name that is not a
/// registered tool selects nothing. This only narrows what is offered: policy tiers, taint and confirmation
/// still apply to every call.
public struct ToolSelection: Codable, Sendable, Equatable {
    public var allow: [String]?
    public var exclude: [String]

    public static let all = ToolSelection(allow: nil, exclude: [])

    public init(allow: [String]? = nil, exclude: [String] = []) {
        self.allow = allow
        self.exclude = exclude
    }

    enum CodingKeys: String, CodingKey {
        case allow, exclude
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.allow = try container.decodeIfPresent([String].self, forKey: .allow)
        self.exclude = try container.decodeIfPresent([String].self, forKey: .exclude) ?? []
    }

    public var isUnrestricted: Bool {
        allow == nil && exclude.isEmpty
    }

    public func permits(_ toolName: String) -> Bool {
        if Self.matches(exclude, toolName) {
            return false
        }
        guard let allow else { return true }
        return Self.matches(allow, toolName)
    }

    private static func matches(_ selectors: [String], _ toolName: String) -> Bool {
        selectors.contains { selector in
            let trimmed = selector.trimmingCharacters(in: .whitespaces)
            return trimmed == "*" || trimmed == toolName
        }
    }
}
