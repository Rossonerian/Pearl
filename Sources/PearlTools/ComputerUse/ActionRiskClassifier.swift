import Foundation
import PearlCore

/// Tool metadata the classifier needs for runTool decisions.
public struct ToolRiskInfo: Sendable, Equatable {
    public let tier: ToolTier
    public let requiresConfirmation: Bool
    public init(tier: ToolTier, requiresConfirmation: Bool) {
        self.tier = tier
        self.requiresConfirmation = requiresConfirmation
    }
}

public struct RiskAssessment: Sendable, Equatable {
    public let risk: ActionRisk
    public let reason: String?
    public init(risk: ActionRisk, reason: String?) {
        self.risk = risk
        self.reason = reason
    }
    public static let safe = RiskAssessment(risk: .safe, reason: nil)
}

/// What the file system says about a file, read before a file is opened.
public struct FileRiskFacts: Sendable, Equatable {
    public let executableBit: Bool     // any execute permission bit is set
    public let executableMagic: Bool   // Mach-O, universal binary, Java class, or a #! script
    public init(executableBit: Bool, executableMagic: Bool) {
        self.executableBit = executableBit
        self.executableMagic = executableMagic
    }
}

/// Pure risk classification for computer-use actions. Reads the file system only for openFile.
public enum ActionRiskClassifier {

    /// Labels that mean "this button commits something outside the app" or is hard to undo.
    public static let destructivePattern = RiskLexicon.destructivePattern

    /// Labels that mean a credential, payment or identity secret is being entered.
    public static let credentialPattern = RiskLexicon.credentialPattern

    /// File extensions that can run code or install software when opened.
    static let executableExtensions: Set<String> = [
        "app", "command", "sh", "bash", "zsh", "py", "rb", "pl", "scpt", "scptd", "applescript",
        "workflow", "action", "shortcut", "mobileconfig", "pkg", "mpkg", "dmg", "webloc", "inetloc",
        "terminal", "tool", "jar", "bat", "js", "vbs", "ps1"
    ]

    /// Sends the classification for any action, without a previous action or file facts.
    public static func classify(
        action: AgentAction,
        snapshot: ScreenSnapshot,
        appBundleID: String?,
        policy: ComputerUsePolicy = .defaultPolicy,
        toolInfo: (String) -> ToolRiskInfo? = ActionRiskClassifier.defaultToolInfo
    ) -> ActionRisk {
        assess(action: action, snapshot: snapshot, appBundleID: appBundleID, policy: policy, toolInfo: toolInfo).risk
    }

    /// Full assessment.
    /// - `previousAction`: the action executed before this one in the run (used for setText-then-submit).
    /// - `facts`: window and element facts captured with the snapshot (focus, dialogs, System Settings panes).
    /// - `skillRisk`: resolver for Pearl skills. nil means unknown, which is treated as confirm.
    /// - `fileProbe`: reads file permissions and magic bytes for openFile.
    public static func assess(
        action: AgentAction,
        snapshot: ScreenSnapshot,
        appBundleID: String?,
        policy: ComputerUsePolicy = .defaultPolicy,
        toolInfo: (String) -> ToolRiskInfo? = ActionRiskClassifier.defaultToolInfo,
        previousAction: AgentAction? = nil,
        facts: SnapshotFacts? = nil,
        skillRisk: (String) -> ActionRisk? = { _ in nil },
        fileProbe: (String) -> FileRiskFacts = ActionRiskClassifier.inspectFile
    ) -> RiskAssessment {
        let bundle = appBundleID ?? snapshot.bundleID
        let appName = snapshot.appName
        let forbid: (String) -> RiskAssessment = { RiskAssessment(risk: .forbidden, reason: $0) }
        let confirm: (String) -> RiskAssessment = { RiskAssessment(risk: .confirm, reason: $0) }
        let isAccessibility = snapshot.source == .accessibility

        func element(_ id: Int) -> UIElementRef? {
            snapshot.elements.first(where: { $0.id == id })
        }

        // Gate shared by every interacting action. Returns nil when the action may proceed to its own checks.
        func interactingGate() -> RiskAssessment? {
            let settings = isSettingsApp(bundle)
            if settings, isForbiddenSettingsPane(snapshot: snapshot, facts: facts) {
                return forbid("Actions in System Settings privacy, security, login item, sharing or user panes are not allowed.")
            }
            if policy.isDenied(bundleID: bundle, appName: appName) {
                return forbid("\(appName) is on Pearl's denied app list.")
            }
            if !policy.isAllowed(bundleID: bundle, appName: appName) {
                return forbid("\(appName) is not on Pearl's allowed app list.")
            }
            if settings {
                return confirm("Any action in System Settings needs confirmation.")
            }
            return nil
        }

        switch action {
        case .done, .fail, .ask, .wait:
            return .safe

        case .openApp(let name):
            if policy.isDenied(bundleID: nil, appName: name) {
                return forbid("\(name) is on Pearl's denied app list.")
            }
            return .safe

        case .openURL(let raw):
            guard let url = URL(string: raw), let scheme = url.scheme?.lowercased() else {
                return confirm("Unrecognised URL; confirmation required.")
            }
            if scheme == "http" || scheme == "https" {
                return .safe
            }
            if scheme == "javascript" || scheme == "data" || scheme == "vbscript" {
                return forbid("Executable URL schemes are not allowed.")
            }
            if scheme == "x-apple.systempreferences", LabelFolding.fold(raw).range(of: settingsPanePattern, options: .regularExpression) != nil {
                return forbid("Opening System Settings privacy, security, login item or user panes is not allowed.")
            }
            return confirm("Opening a \(scheme): link needs confirmation.")

        case .openFile(let path):
            let canonical = canonicalPath(path)
            let ext = (canonical as NSString).pathExtension.lowercased()
            let name = (canonical as NSString).lastPathComponent
            if executableExtensions.contains(ext) {
                return confirm("Opening '\(name)' can run code; confirmation required.")
            }
            let probe = fileProbe(canonical)
            if probe.executableBit || probe.executableMagic {
                return confirm("'\(name)' is executable; opening it can run code. Confirmation required.")
            }
            return .safe

        case .press(let id):
            if let gate = interactingGate() { return gate }
            guard let target = element(id) else {
                return confirm("No element \(id) is in this snapshot; confirmation required.")
            }
            if !isAccessibility {
                return confirm("'\(target.label)' was read from a screenshot; confirmation required.")
            }
            if facts?.elements[id]?.inDialog == true {
                return confirm("'\(target.label)' is in a dialog or sheet; confirmation required.")
            }
            if target.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return confirm("Unlabelled \(target.role) may commit something; confirmation required.")
            }
            if isDestructiveLabel(target.label) {
                return confirm("'\(target.label)' may send, delete or pay for something.")
            }
            return .safe

        case .setText(let id, let text):
            let target = element(id)
            if let typedReason = textForbiddenReason(text: text, label: target?.label) {
                return forbid(typedReason)
            }
            if let target {
                if target.isSecure {
                    return forbid("Pearl never types into secure (password) fields.")
                }
                if isCredentialLabel(target.label) {
                    return forbid("'\(target.label)' looks like a credential or payment field.")
                }
            }
            if policy.isSetTextDenied(bundleID: bundle, appName: appName) {
                return forbid("Typing into \(appName) is not allowed by Pearl's app policy.")
            }
            if let gate = interactingGate() { return gate }
            if !isAccessibility {
                return confirm("Typing into text read from a screenshot needs confirmation.")
            }
            if target == nil {
                return confirm("No element \(id) is in this snapshot; confirmation required.")
            }
            return .safe

        case .selectMenu(let path):
            if let gate = interactingGate() { return gate }
            if path.contains(where: { isDestructiveLabel($0) }) {
                return confirm("Menu item '\(path.joined(separator: " > "))' may delete, send or pay for something.")
            }
            return .safe

        case .keyShortcut(let raw):
            if let gate = interactingGate() { return gate }
            guard let chord = KeyShortcutParser.parse(raw) else {
                return confirm("Unrecognised key shortcut '\(raw)'; confirmation required.")
            }
            if policy.isKeysDenied(bundleID: bundle, appName: appName) {
                return forbid("Keystrokes to \(appName) can run commands and are not allowed.")
            }
            if let ruled = chordRuling(chord) {
                switch ruled.risk {
                case .forbidden:
                    return forbid("'\(raw)' \(ruled.reason) and is not allowed.")
                default:
                    return confirm("'\(raw)' \(ruled.reason); confirmation required.")
                }
            }
            if policy.isKeysConfirm(bundleID: bundle, appName: appName) {
                return confirm("Keystrokes to \(appName) can run terminal commands; confirmation required.")
            }
            if isPlainReturnOrSpace(chord) {
                // Plain Return and Space submit forms or press buttons. Only an explicit app allowlist makes them safe.
                if policy.isPlainReturnSafe(bundleID: bundle, appName: appName),
                   !submitTriggered(snapshot: snapshot, facts: facts, previousAction: previousAction) {
                    return .safe
                }
                return confirm("'\(raw)' can submit a form or press a button; confirmation required.")
            }
            if isSubmitChord(chord), submitTriggered(snapshot: snapshot, facts: facts, previousAction: previousAction) {
                return confirm("'\(raw)' can submit text you just entered; confirmation required.")
            }
            return .safe

        case .scroll:
            if let gate = interactingGate() { return gate }
            return .safe

        case .runSkill(let name, let arguments):
            guard let resolved = skillRisk(name) else {
                return confirm("Skill '\(name)' is unknown; confirmation required.")
            }
            if resolved == .forbidden {
                return forbid("Skill '\(name)' is not allowed.")
            }
            // Name and argument text can only raise the risk, never lower it.
            let texts = [name] + Array(arguments.keys) + Array(arguments.values)
            if resolved == .confirm || texts.contains(where: { isDestructiveLabel($0) }) {
                return confirm("Skill '\(name)' may send, delete or pay for something; confirmation required.")
            }
            return .safe

        case .runTool(let name, let arguments):
            guard let info = toolInfo(name) else {
                return confirm("Tool '\(name)' is unknown; confirmation required.")
            }
            if info.tier >= .t3WorkspaceChanges || info.requiresConfirmation {
                return confirm("Tool '\(name)' changes things on this Mac; confirmation required.")
            }
            if arguments.values.contains(where: { isDestructiveLabel($0) }) {
                return confirm("Tool '\(name)' has arguments that look destructive; confirmation required.")
            }
            return .safe
        }
    }

    // MARK: - Submit keys

    /// True when the focused element can take text or press, or when the screen text is not from Accessibility,
    /// or when the previous action typed text. Unknown focus counts as triggered (fail closed).
    static func submitTriggered(snapshot: ScreenSnapshot, facts: SnapshotFacts?, previousAction: AgentAction?) -> Bool {
        if snapshot.source != .accessibility { return true }
        if let previousAction, case .setText = previousAction { return true }
        guard let focusedID = facts?.elements.first(where: { $0.value.isFocused })?.key,
              let focused = snapshot.elements.first(where: { $0.id == focusedID }) else {
            return true
        }
        return submitRoles.contains(focused.role)
    }

    static let submitRoles: Set<String> = ["textField", "textArea", "searchField", "comboBox", "button", "unknown"]

    static func isPlainReturnOrSpace(_ chord: KeyChord) -> Bool {
        let isReturn = chord.keyCode == 0x24 || chord.keyCode == 0x4C
        let isSpace = chord.keyCode == 0x31
        return (isReturn || isSpace) && !chord.modifiers.contains(.command)
    }

    /// cmd+return, cmd+enter, and cmd+shift+d submit a dialog or message.
    static func isSubmitChord(_ chord: KeyChord) -> Bool {
        let commandReturn = (chord.keyCode == 0x24 || chord.keyCode == 0x4C) && chord.modifiers.contains(.command)
        let commandShiftD = chord.keyCode == 0x02 && chord.modifiers.contains(.command) && chord.modifiers.contains(.shift)
        return commandReturn || commandShiftD
    }

    // MARK: - Chords

    /// A rule matches when the key is the same and the chord has at least the required modifiers,
    /// so ctrl+cmd+q and cmd+opt+q are both caught by the cmd+q rule.
    struct ChordRule {
        let key: UInt16
        let required: Set<KeyModifier>
        let risk: ActionRisk
        let reason: String
    }

    static let chordRules: [ChordRule] = [
        ChordRule(key: 0x0C, required: [.command, .shift], risk: .forbidden, reason: "logs out or quits everything"),
        ChordRule(key: 0x33, required: [.command], risk: .confirm, reason: "deletes items"),
        ChordRule(key: 0x75, required: [.command], risk: .confirm, reason: "deletes items"),
        ChordRule(key: 0x0C, required: [.command], risk: .confirm, reason: "can quit an app"),
        ChordRule(key: 0x0D, required: [.command], risk: .confirm, reason: "can close a window or document"),
        ChordRule(key: 0x35, required: [.command, .option], risk: .confirm, reason: "can force quit an app")
    ]

    /// The most severe rule that matches the chord, if any.
    static func chordRuling(_ chord: KeyChord) -> ChordRule? {
        chordRules
            .filter { $0.key == chord.keyCode && chord.modifiers.isSuperset(of: $0.required) }
            .max { $0.risk < $1.risk }
    }

    // MARK: - Helpers

    /// Returns a reason when the typed text itself is a card number, CVV, IBAN or SSN.
    static func textForbiddenReason(text: String, label: String?) -> String? {
        if containsLuhnValidCardNumber(text) {
            return "Pearl never types payment card numbers."
        }
        if looksLikeIBAN(text) {
            return "Pearl never types bank account numbers (IBAN)."
        }
        if looksLikeSSN(text) {
            return "Pearl never types government ID numbers."
        }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if let label, trimmed.range(of: #"^\d{3,4}$"#, options: .regularExpression) != nil,
           LabelFolding.fold(label).range(of: #"cvv|cvc|security code|verification code|card verification"#, options: .regularExpression) != nil {
            return "Pearl never types card security codes (CVV)."
        }
        return nil
    }

    public static func isDestructiveLabel(_ label: String) -> Bool {
        RiskLexicon.matchesDestructive(label)
    }

    public static func isCredentialLabel(_ label: String) -> Bool {
        RiskLexicon.matchesCredential(label)
    }

    /// True when the text contains a run of 13 to 19 digits (spaces or dashes allowed) that passes Luhn.
    public static func containsLuhnValidCardNumber(_ text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: #"\d(?:[ -]?\d){12,18}"#) else { return false }
        let range = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, range: range) {
            guard let r = Range(match.range, in: text) else { continue }
            let digits = text[r].filter { $0.isASCII && $0.isNumber }
            if digits.count >= 13 && digits.count <= 19 && luhnValid(String(digits)) {
                return true
            }
        }
        return false
    }

    static func luhnValid(_ digits: String) -> Bool {
        var sum = 0
        var double = false
        for ch in digits.reversed() {
            guard let d = ch.wholeNumberValue else { return false }
            var v = d
            if double {
                v *= 2
                if v > 9 { v -= 9 }
            }
            sum += v
            double.toggle()
        }
        return sum % 10 == 0
    }

    static func looksLikeIBAN(_ text: String) -> Bool {
        let compact = text.uppercased().filter { !$0.isWhitespace }
        guard compact.count >= 15, compact.count <= 34 else { return false }
        return compact.range(of: #"^[A-Z]{2}\d{2}[A-Z0-9]{11,30}$"#, options: .regularExpression) != nil
    }

    static func looksLikeSSN(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespaces).range(of: #"^\d{3}-\d{2}-\d{4}$"#, options: .regularExpression) != nil
    }

    // MARK: - Paths

    /// Expands ~, resolves file:// URLs, follows symlinks and standardises the path. Classify and execute this path.
    public static func canonicalPath(_ raw: String) -> String {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.lowercased().hasPrefix("file://"), let url = URL(string: path) {
            path = url.path
        }
        let expanded = (path as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Reads execute bits and the first four bytes. Directories and missing files report no facts.
    public static func inspectFile(_ path: String) -> FileRiskFacts {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return FileRiskFacts(executableBit: false, executableMagic: false)
        }
        var executableBit = false
        if let attributes = try? fm.attributesOfItem(atPath: path),
           let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue {
            executableBit = mode & 0o111 != 0
        }
        var magic = false
        if let handle = FileHandle(forReadingAtPath: path) {
            defer { try? handle.close() }
            let head = (try? handle.read(upToCount: 4)) ?? Data()
            magic = isExecutableMagic(Array(head))
        }
        return FileRiskFacts(executableBit: executableBit, executableMagic: magic)
    }

    /// Mach-O (32 and 64 bit, both byte orders), fat binaries, Java class files, and #! scripts.
    static func isExecutableMagic(_ bytes: [UInt8]) -> Bool {
        if bytes.count >= 2, bytes[0] == 0x23, bytes[1] == 0x21 { return true }
        guard bytes.count >= 4 else { return false }
        let head = Array(bytes.prefix(4))
        let magics: [[UInt8]] = [
            [0xFE, 0xED, 0xFA, 0xCE], [0xFE, 0xED, 0xFA, 0xCF],
            [0xCE, 0xFA, 0xED, 0xFE], [0xCF, 0xFA, 0xED, 0xFE],
            [0xCA, 0xFE, 0xBA, 0xBE]
        ]
        return magics.contains(head)
    }

    // MARK: - System Settings

    static let settingsBundles: Set<String> = ["com.apple.systempreferences", "com.apple.settings"]

    /// Folded pattern for panes that hold privacy, security, login items, sharing, profiles, passwords or updates.
    /// Includes common localized titles (de, fr, es, it, pt); the window identifier is checked as well.
    static let settingsPanePattern = #"privacy|security|securit|login ?items|users (and|&) groups|sharing|profiles|touch ?id|password|software ?update|datenschutz|sicherheit|confidentialit|privacidad|seguridad|privacidade|seguranca|sicurezza|anmeldeobjekte|benutzer|utenti|utilisateurs|usuarios|usuários|freigabe|profil"#

    static func isSettingsApp(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return settingsBundles.contains(bundleID.lowercased())
    }

    /// True when the open System Settings pane is one of the sensitive ones. Uses the window identifier and title,
    /// not the sidebar, because the sidebar always lists every pane.
    public static func isForbiddenSettingsPane(snapshot: ScreenSnapshot, facts: SnapshotFacts?) -> Bool {
        let texts = [facts?.windowIdentifier, snapshot.windowTitle].compactMap { $0 }
        return texts.contains { LabelFolding.fold($0).range(of: settingsPanePattern, options: .regularExpression) != nil }
    }

    /// Kept for callers that only have a snapshot.
    public static func isSensitiveSettingsPane(snapshot: ScreenSnapshot, bundleID: String?) -> Bool {
        isSettingsApp(bundleID) && isForbiddenSettingsPane(snapshot: snapshot, facts: nil)
    }

    /// Default tool lookup backed by the shared catalog.
    public static func defaultToolInfo(_ name: String) -> ToolRiskInfo? {
        let catalog = CentralToolCatalog.shared
        guard let tool = catalog.tool(named: name) else { return nil }
        let requiresConfirmation = catalog.metadata(for: name)?.requiresConfirmation ?? false
        return ToolRiskInfo(tier: tool.tier, requiresConfirmation: requiresConfirmation)
    }
}
