import Foundation

/// Per-app policy for computer use. Entries match either a bundle identifier or a display name,
/// case-insensitively.
///
/// Built-in lists below always apply, whatever the persisted user policy says, so a policy saved by an
/// older version cannot silently drop the protections for credential stores, security prompts or terminals.
public struct ComputerUsePolicy: Codable, Sendable, Equatable {
    /// Apps Pearl must never act in (every interacting action is forbidden).
    public var deniedApps: [String]
    /// Apps where typing text into fields is forbidden (other actions still allowed).
    public var setTextDeniedApps: [String]
    /// When non-nil, interacting actions are only allowed in these apps (openApp is always allowed).
    public var allowedApps: [String]?
    /// Apps where a plain Return or Space may be sent without confirmation. Empty by default.
    public var plainReturnSafeApps: [String]?

    public init(deniedApps: [String], setTextDeniedApps: [String], allowedApps: [String]? = nil, plainReturnSafeApps: [String]? = nil) {
        self.deniedApps = deniedApps
        self.setTextDeniedApps = setTextDeniedApps
        self.allowedApps = allowedApps
        self.plainReturnSafeApps = plainReturnSafeApps
    }

    // MARK: - Built-in lists (always applied)

    /// Credential stores and system security prompts. Every interacting action is forbidden.
    public static let builtInDeniedApps: [String] = [
        "com.apple.keychainaccess", "Keychain Access",
        "com.apple.Passwords", "Passwords",
        "com.1password.1password", "com.agilebits.onepassword7", "com.agilebits.onepassword-osx", "1Password",
        "com.bitwarden.desktop", "Bitwarden",
        "com.lastpass.lastpassmacapp", "LastPass",
        "com.dashlane.dashlanephonefinal", "Dashlane",
        "org.keepassxc.keepassxc", "KeePassXC",
        "in.sinew.enpass-desktop", "Enpass",
        "ch.protonmail.pass", "Proton Pass",
        "com.apple.SecurityAgent", "SecurityAgent",
        "com.apple.UserNotificationCenter", "UserNotificationCenter",
        "com.apple.LocalAuthentication.UIAgent", "LocalAuthentication.UIAgent",
        "com.apple.coreservices.uiagent", "CoreServicesUIAgent"
    ]

    /// Terminals and code runners. Typed text and key chords could run commands, so both are forbidden.
    public static let builtInTerminalApps: [String] = [
        "com.apple.Terminal", "Terminal",
        "com.googlecode.iterm2", "iTerm", "iTerm2",
        "dev.warp.Warp-Stable", "Warp",
        "com.mitchellh.ghostty", "Ghostty",
        "org.alacritty", "Alacritty",
        "net.kovidgoyal.kitty", "kitty",
        "com.github.wez.wezterm", "WezTerm",
        "co.zeit.hyper", "Hyper",
        "com.apple.ScriptEditor2", "Script Editor",
        "com.apple.Automator", "Automator",
        "com.apple.shortcuts", "Shortcuts",
        "com.apple.dt.Xcode", "Xcode"
    ]

    /// Editors with an integrated terminal. Typed text is allowed, but key chords always need confirmation.
    public static let builtInKeyConfirmApps: [String] = [
        "com.microsoft.VSCode", "Visual Studio Code",
        "com.todesktop.230313mzl4w4u92", "Cursor",
        "dev.zed.Zed", "Zed"
    ]

    /// Default policy: credential stores are off limits, and terminals never receive typed text.
    public static let defaultPolicy = ComputerUsePolicy(
        deniedApps: builtInDeniedApps,
        setTextDeniedApps: builtInTerminalApps,
        allowedApps: nil,
        plainReturnSafeApps: nil
    )

    public static let storageKey = "pearl.agent.appPolicy"

    /// Loads the persisted policy, or the default when nothing (or something unreadable) is stored.
    public static func load(from defaults: UserDefaults = .standard) -> ComputerUsePolicy {
        guard let data = defaults.data(forKey: storageKey),
              let policy = try? JSONDecoder().decode(ComputerUsePolicy.self, from: data) else {
            return .defaultPolicy
        }
        return policy
    }

    public func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    // MARK: - Queries

    public func isDenied(bundleID: String?, appName: String?) -> Bool {
        Self.matches(Self.builtInDeniedApps + deniedApps, bundleID: bundleID, appName: appName)
    }

    public func isSetTextDenied(bundleID: String?, appName: String?) -> Bool {
        Self.matches(Self.builtInTerminalApps + setTextDeniedApps, bundleID: bundleID, appName: appName)
    }

    /// Key chords are forbidden in terminals and code runners.
    public func isKeysDenied(bundleID: String?, appName: String?) -> Bool {
        Self.matches(Self.builtInTerminalApps, bundleID: bundleID, appName: appName)
    }

    /// Key chords in these editors always need confirmation.
    public func isKeysConfirm(bundleID: String?, appName: String?) -> Bool {
        Self.matches(Self.builtInKeyConfirmApps, bundleID: bundleID, appName: appName)
    }

    /// True only when the user has explicitly allowlisted the app for plain Return or Space.
    public func isPlainReturnSafe(bundleID: String?, appName: String?) -> Bool {
        Self.matches(plainReturnSafeApps ?? [], bundleID: bundleID, appName: appName)
    }

    /// True when no allowlist is configured, or the app is on it.
    public func isAllowed(bundleID: String?, appName: String?) -> Bool {
        guard let allowedApps else { return true }
        return Self.matches(allowedApps, bundleID: bundleID, appName: appName)
    }

    static func matches(_ entries: [String], bundleID: String?, appName: String?) -> Bool {
        let wanted = [bundleID, appName].compactMap { $0?.lowercased() }.filter { !$0.isEmpty }
        let set = Set(entries.map { $0.lowercased() })
        return wanted.contains { set.contains($0) }
    }
}
