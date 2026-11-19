import Foundation

/// Limits for building a screen snapshot. Kept in one place so the model-facing size stays bounded.
public enum SnapshotLimits {
    public static let maxElements = 60
    public static let maxDepth = 12
    public static let maxNodes = 600
    public static let walkBudget: TimeInterval = 0.3
    public static let visibleTextLimit = 1500
    public static let labelLimit = 80
    public static let valueLimit = 200
    public static let minimumAccessibilityElements = 3
}

/// Signals used to rank candidate elements. Higher scores come first.
public struct RankKey: Sendable, Equatable {
    public let isModal: Bool        // inside a sheet or dialog
    public let isFocused: Bool      // has keyboard focus
    public let isEnabled: Bool
    public let isOnScreen: Bool
    public let hasLabel: Bool
    public let roleWeight: Int      // 0...2, see `ElementRanking.roleWeight(for:)`

    public init(isModal: Bool, isFocused: Bool, isEnabled: Bool, isOnScreen: Bool, hasLabel: Bool, roleWeight: Int) {
        self.isModal = isModal
        self.isFocused = isFocused
        self.isEnabled = isEnabled
        self.isOnScreen = isOnScreen
        self.hasLabel = hasLabel
        self.roleWeight = roleWeight
    }

    public var score: Int {
        (isModal ? 8 : 0) + (isFocused ? 4 : 0) + (isEnabled ? 3 : 0) + (isOnScreen ? 3 : 0)
            + (hasLabel ? 3 : 0) + roleWeight
    }
}

public enum ElementRanking {

    /// Orders items by score (stable: equal scores keep discovery order), then caps the count.
    public static func rank<T>(_ items: [T], key: (T) -> RankKey, cap: Int = SnapshotLimits.maxElements) -> [T] {
        let scored = items.enumerated().map { (index: $0.offset, score: key($0.element).score, item: $0.element) }
        let sorted = scored.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.index < rhs.index
        }
        return Array(sorted.prefix(max(0, cap)).map { $0.item })
    }

    public static func roleWeight(for role: String) -> Int {
        switch role {
        case "button", "textField", "textArea", "searchField", "checkbox", "menuItem":
            return 2
        case "link", "popUpButton", "menuButton", "comboBox", "tab", "radioButton", "slider", "row", "cell":
            return 1
        default:
            return 0
        }
    }
}

public enum LabelNormalizer {
    /// Collapses whitespace, trims, and caps length. Returns "" for nil input.
    public static func clean(_ raw: String?, limit: Int = SnapshotLimits.labelLimit) -> String {
        guard let raw else { return "" }
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return String(collapsed.prefix(limit))
    }
}

public enum VisibleTextBuilder {
    /// Joins readable text fragments with newlines, dropping empties and consecutive duplicates.
    public static func build(_ parts: [String], limit: Int = SnapshotLimits.visibleTextLimit) -> String {
        var lines: [String] = []
        for part in parts {
            let cleaned = LabelNormalizer.clean(part, limit: .max)
            guard !cleaned.isEmpty else { continue }
            if lines.last == cleaned { continue }
            lines.append(cleaned)
        }
        return String(lines.joined(separator: "\n").prefix(limit))
    }
}

public enum ObservationPlanner {
    /// The OCR fallback runs when Accessibility is not trusted or the AX tree is nearly empty.
    public static func shouldUseOCR(
        axTrusted: Bool,
        accessibilityElementCount: Int,
        minimumElements: Int = SnapshotLimits.minimumAccessibilityElements
    ) -> Bool {
        !axTrusted || accessibilityElementCount < minimumElements
    }
}
