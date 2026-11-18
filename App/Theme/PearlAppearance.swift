import AppKit
import Combine

public extension Notification.Name {
    /// Posted on the default notification center whenever any `PearlAppearance` setting changes.
    static let pearlAppearanceChanged = Notification.Name("pearl.appearanceChanged")

    /// Posted by Settings → Appearance → "Preview HUD". `AppDelegate` shows the HUD briefly in response.
    static let pearlPreviewHUD = Notification.Name("pearl.previewHUD")
}

// MARK: - Enumerations

public enum AccentPreset: String, CaseIterable, Identifiable, Sendable {
    case amber
    case teal
    case blue
    case violet
    case rose
    case graphite
    case system

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .amber: return "Amber"
        case .teal: return "Teal"
        case .blue: return "Blue"
        case .violet: return "Violet"
        case .rose: return "Rose"
        case .graphite: return "Graphite"
        case .system: return "System"
        }
    }

    /// sRGB color for the preset. `.system` follows the user's macOS accent color.
    public var color: NSColor {
        switch self {
        case .amber: return NSColor(srgbRed: 0.96, green: 0.72, blue: 0.30, alpha: 1.0)
        case .teal: return NSColor(srgbRed: 0.18, green: 0.78, blue: 0.76, alpha: 1.0)
        case .blue: return NSColor(srgbRed: 0.27, green: 0.56, blue: 1.00, alpha: 1.0)
        case .violet: return NSColor(srgbRed: 0.66, green: 0.48, blue: 1.00, alpha: 1.0)
        case .rose: return NSColor(srgbRed: 1.00, green: 0.42, blue: 0.58, alpha: 1.0)
        case .graphite: return NSColor(srgbRed: 0.66, green: 0.68, blue: 0.72, alpha: 1.0)
        case .system:
            return NSColor.controlAccentColor.usingColorSpace(.sRGB)
                ?? NSColor(srgbRed: 0.27, green: 0.56, blue: 1.00, alpha: 1.0)
        }
    }
}

public enum GlassStyle: String, CaseIterable, Identifiable, Sendable {
    /// Standard Liquid Glass.
    case regular
    /// More transparent Liquid Glass.
    case clear
    /// Standard Liquid Glass tinted toward the accent color by `tintStrength`.
    case tinted

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .regular: return "Regular"
        case .clear: return "Clear"
        case .tinted: return "Tinted"
        }
    }
}

public enum HUDSize: String, CaseIterable, Identifiable, Sendable {
    case compact
    case regular
    case large

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .compact: return "Compact"
        case .regular: return "Regular"
        case .large: return "Large"
        }
    }

    public var scale: CGFloat {
        switch self {
        case .compact: return 0.9
        case .regular: return 1.0
        case .large: return 1.15
        }
    }
}

public enum HUDPosition: String, CaseIterable, Identifiable, Sendable {
    /// Top-center, anchored under the notch.
    case notch
    case topLeft
    case topRight
    /// Bottom-center. The panel grows upward from the bottom edge.
    case bottomCenter

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .notch: return "Top Center (Notch)"
        case .topLeft: return "Top Left"
        case .topRight: return "Top Right"
        case .bottomCenter: return "Bottom Center"
        }
    }
}

public enum AnimationSpeed: String, CaseIterable, Identifiable, Sendable {
    case snappy
    case normal
    case relaxed

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .snappy: return "Snappy"
        case .normal: return "Normal"
        case .relaxed: return "Relaxed"
        }
    }

    public var duration: TimeInterval {
        switch self {
        case .snappy: return 0.12
        case .normal: return 0.18
        case .relaxed: return 0.28
        }
    }
}

public enum TextScale: String, CaseIterable, Identifiable, Sendable {
    case small
    case regular
    case large

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .small: return "Small"
        case .regular: return "Regular"
        case .large: return "Large"
        }
    }

    public var factor: CGFloat {
        switch self {
        case .small: return 0.92
        case .regular: return 1.0
        case .large: return 1.12
        }
    }
}

/// Visual used while Pearl listens, thinks, or speaks.
public enum VoiceVisualStyle: String, CaseIterable, Identifiable, Sendable {
    /// Soft gradient glow hugging the capsule's sides and bottom edge. Not the default; it needs glow insets.
    case aura
    /// Glossy accent-colored sphere at the left end of the capsule. Default style.
    case orb
    /// Organic metaball-style blob that wobbles with the voice level.
    case blob
    /// Five smoothed accent-gradient level bars.
    case bars

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .aura: return "Edge Glow"
        case .orb: return "Orb"
        case .blob: return "Blob"
        case .bars: return "Bars"
        }
    }
}

// MARK: - Settings store

/// User-facing appearance settings for the HUD and other Pearl surfaces.
///
/// Every mutation is persisted to `UserDefaults` under `pearl.appearance.*` keys and posts
/// `Notification.Name.pearlAppearanceChanged`, so observers can re-apply live without relaunch.
@MainActor
public final class PearlAppearance: ObservableObject {
    public static let shared = PearlAppearance()

    public static let defaultAccent: AccentPreset = .amber
    public static let defaultGlassStyle: GlassStyle = .regular
    public static let defaultTintStrength: Double = 0.12
    public static let defaultHUDSize: HUDSize = .regular
    public static let defaultHUDPosition: HUDPosition = .notch
    public static let defaultAnimationSpeed: AnimationSpeed = .normal
    public static let defaultTextScale: TextScale = .regular
    public static let defaultShowHistoryCards: Bool = true
    public static let defaultVoiceVisualStyle: VoiceVisualStyle = .orb

    public static let tintStrengthRange: ClosedRange<Double> = 0.0...0.5

    private enum Key {
        static let accent = "pearl.appearance.accent"
        static let glassStyle = "pearl.appearance.glassStyle"
        static let tintStrength = "pearl.appearance.tintStrength"
        static let hudSize = "pearl.appearance.hudSize"
        static let hudPosition = "pearl.appearance.hudPosition"
        static let animationSpeed = "pearl.appearance.animationSpeed"
        static let textScale = "pearl.appearance.textScale"
        static let showHistoryCards = "pearl.appearance.showHistoryCards"
        static let voiceVisualStyle = "pearl.appearance.voiceVisualStyle"
        static let orbMigrated = "pearl.appearance.orbMigrated"
    }

    private let defaults: UserDefaults
    private var suspendNotifications = false

    @Published public var accent: AccentPreset {
        didSet { persistAndNotify(accent.rawValue, Key.accent) }
    }

    @Published public var glassStyle: GlassStyle {
        didSet { persistAndNotify(glassStyle.rawValue, Key.glassStyle) }
    }

    /// Accent tint opacity used when `glassStyle == .tinted`. Clamped to `0...0.5`.
    @Published public var tintStrength: Double {
        didSet {
            let clamped = min(max(tintStrength, Self.tintStrengthRange.lowerBound), Self.tintStrengthRange.upperBound)
            if clamped != tintStrength { tintStrength = clamped }
            persistAndNotify(tintStrength, Key.tintStrength)
        }
    }

    @Published public var hudSize: HUDSize {
        didSet { persistAndNotify(hudSize.rawValue, Key.hudSize) }
    }

    @Published public var hudPosition: HUDPosition {
        didSet { persistAndNotify(hudPosition.rawValue, Key.hudPosition) }
    }

    @Published public var animationSpeed: AnimationSpeed {
        didSet { persistAndNotify(animationSpeed.rawValue, Key.animationSpeed) }
    }

    @Published public var textScale: TextScale {
        didSet { persistAndNotify(textScale.rawValue, Key.textScale) }
    }

    /// Whether the HUD history panel renders turns as cards (true) or as plain rows (false).
    @Published public var showHistoryCards: Bool {
        didSet { persistAndNotify(showHistoryCards, Key.showHistoryCards) }
    }

    /// Visual shown during voice listening, thinking, and speaking.
    @Published public var voiceVisualStyle: VoiceVisualStyle {
        didSet { persistAndNotify(voiceVisualStyle.rawValue, Key.voiceVisualStyle) }
    }

    // MARK: Init

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.accent = Self.readEnum(defaults, Key.accent, default: Self.defaultAccent)
        self.glassStyle = Self.readEnum(defaults, Key.glassStyle, default: Self.defaultGlassStyle)
        let storedTint = defaults.object(forKey: Key.tintStrength) == nil
            ? Self.defaultTintStrength
            : defaults.double(forKey: Key.tintStrength)
        self.tintStrength = min(max(storedTint, Self.tintStrengthRange.lowerBound), Self.tintStrengthRange.upperBound)
        self.hudSize = Self.readEnum(defaults, Key.hudSize, default: Self.defaultHUDSize)
        self.hudPosition = Self.readEnum(defaults, Key.hudPosition, default: Self.defaultHUDPosition)
        self.animationSpeed = Self.readEnum(defaults, Key.animationSpeed, default: Self.defaultAnimationSpeed)
        self.textScale = Self.readEnum(defaults, Key.textScale, default: Self.defaultTextScale)
        self.showHistoryCards = defaults.object(forKey: Key.showHistoryCards) == nil
            ? Self.defaultShowHistoryCards
            : defaults.bool(forKey: Key.showHistoryCards)
        Self.migrateVoiceStyleToOrbOnce(defaults)
        self.voiceVisualStyle = Self.readEnum(defaults, Key.voiceVisualStyle, default: Self.defaultVoiceVisualStyle)
    }

    /// The orb replaced edge glow as the default. A stored "aura" is switched to "orb" once; the flag keeps
    /// later explicit choices of Edge Glow intact.
    private static func migrateVoiceStyleToOrbOnce(_ defaults: UserDefaults) {
        guard !defaults.bool(forKey: Key.orbMigrated) else { return }
        if defaults.string(forKey: Key.voiceVisualStyle) == VoiceVisualStyle.aura.rawValue {
            defaults.set(VoiceVisualStyle.orb.rawValue, forKey: Key.voiceVisualStyle)
        }
        defaults.set(true, forKey: Key.orbMigrated)
    }

    private static func readEnum<E: RawRepresentable>(_ defaults: UserDefaults, _ key: String, default fallback: E) -> E where E.RawValue == String {
        guard let raw = defaults.string(forKey: key), let value = E(rawValue: raw) else { return fallback }
        return value
    }

    // MARK: Derived values

    /// The resolved accent color used by HUD surfaces.
    public var accentColor: NSColor { accent.color }

    /// Tint applied to glass when `glassStyle == .tinted`; `nil` otherwise.
    public var glassTintColor: NSColor? {
        guard glassStyle == .tinted else { return nil }
        return accentColor.withAlphaComponent(CGFloat(tintStrength))
    }

    /// Multiplier applied to HUD panel and layout geometry.
    public var hudScale: CGFloat { hudSize.scale }

    /// Multiplier applied to HUD font sizes.
    public var textFontFactor: CGFloat { textScale.factor }

    /// Duration of HUD frame animations. Zero when Reduce Motion is enabled.
    public var animationDuration: TimeInterval {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : animationSpeed.duration
    }

    // MARK: Reset

    /// Restores every setting to its default and posts a single change notification.
    public func reset() {
        suspendNotifications = true
        accent = Self.defaultAccent
        glassStyle = Self.defaultGlassStyle
        tintStrength = Self.defaultTintStrength
        hudSize = Self.defaultHUDSize
        hudPosition = Self.defaultHUDPosition
        animationSpeed = Self.defaultAnimationSpeed
        textScale = Self.defaultTextScale
        showHistoryCards = Self.defaultShowHistoryCards
        voiceVisualStyle = Self.defaultVoiceVisualStyle
        suspendNotifications = false
        NotificationCenter.default.post(name: .pearlAppearanceChanged, object: self)
    }

    // MARK: Persistence

    private func persistAndNotify(_ value: Any, _ key: String) {
        defaults.set(value, forKey: key)
        guard !suspendNotifications else { return }
        NotificationCenter.default.post(name: .pearlAppearanceChanged, object: self)
    }
}
