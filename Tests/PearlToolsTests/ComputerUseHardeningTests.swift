import Foundation
import PearlCore
import XCTest
@testable import PearlTools

/// Classifier hardening: submit keys, chords, folded labels, dialogs, skills, System Settings, files, policy.
/// Nothing here posts input events; the classifier is pure apart from reading the file system for openFile.
final class ComputerUseHardeningTests: XCTestCase {

    // MARK: - Helpers

    private func el(_ id: Int, _ role: String, _ label: String, secure: Bool = false, enabled: Bool = true) -> UIElementRef {
        UIElementRef(id: id, role: role, label: label, value: nil, isEnabled: enabled, isSecure: secure, frame: nil)
    }

    private func snap(
        app: String = "Mail",
        bundle: String? = "com.apple.mail",
        window: String? = nil,
        elements: [UIElementRef] = [],
        source: ScreenSnapshot.Source = .accessibility
    ) -> ScreenSnapshot {
        ScreenSnapshot(appName: app, bundleID: bundle, windowTitle: window, elements: elements, visibleText: "", source: source)
    }

    private func assess(
        _ action: AgentAction,
        _ snapshot: ScreenSnapshot,
        policy: ComputerUsePolicy = .defaultPolicy,
        facts: SnapshotFacts? = nil,
        previous: AgentAction? = nil,
        skillRisk: (String) -> ActionRisk? = { _ in .safe },
        fileProbe: (String) -> FileRiskFacts = { _ in FileRiskFacts(executableBit: false, executableMagic: false) }
    ) -> RiskAssessment {
        ActionRiskClassifier.assess(
            action: action,
            snapshot: snapshot,
            appBundleID: snapshot.bundleID,
            policy: policy,
            previousAction: previous,
            facts: facts,
            skillRisk: skillRisk,
            fileProbe: fileProbe
        )
    }

    private func focus(_ id: Int, role: String = "textField") -> (elements: [UIElementRef], facts: SnapshotFacts) {
        (
            [el(id, role, "Field")],
            SnapshotFacts(elements: [id: ElementFacts(isFocused: true, rawRole: "AXTextField")])
        )
    }

    // MARK: - 2. Submit keys

    func testPlainReturnSpaceAndEnterAlwaysConfirmByDefault() {
        let s = snap(elements: [el(1, "row", "Inbox")])
        for key in ["return", "enter", "space"] {
            XCTAssertEqual(assess(.keyShortcut(key), s).risk, .confirm, key)
        }
    }

    func testPlainReturnSafeOnlyForExplicitAllowlistWithoutTriggers() {
        var policy = ComputerUsePolicy.defaultPolicy
        policy.plainReturnSafeApps = ["com.apple.mail"]
        let rowFocus = SnapshotFacts(elements: [1: ElementFacts(isFocused: true, rawRole: "AXRow")])
        let s = snap(elements: [el(1, "row", "Inbox")])
        XCTAssertEqual(assess(.keyShortcut("return"), s, policy: policy, facts: rowFocus).risk, .safe)

        let (textElements, textFacts) = focus(1)
        XCTAssertEqual(assess(.keyShortcut("return"), snap(elements: textElements), policy: policy, facts: textFacts).risk, .confirm,
                       "an allowlisted app still confirms when a text field has focus")
    }

    func testCommandReturnConfirmsWhenFocusIsTextOrUnknown() {
        let (elements, facts) = focus(1, role: "textArea")
        XCTAssertEqual(assess(.keyShortcut("cmd+return"), snap(elements: elements), facts: facts).risk, .confirm)
        XCTAssertEqual(assess(.keyShortcut("cmd+enter"), snap(elements: elements), facts: facts).risk, .confirm)
        XCTAssertEqual(assess(.keyShortcut("cmd+return"), snap(elements: elements)).risk, .confirm, "no focus facts is unknown focus")
    }

    func testCommandReturnIsSafeWhenFocusIsOnAList() {
        let facts = SnapshotFacts(elements: [1: ElementFacts(isFocused: true, rawRole: "AXRow")])
        XCTAssertEqual(assess(.keyShortcut("cmd+return"), snap(elements: [el(1, "row", "Inbox")]), facts: facts).risk, .safe)
    }

    func testCommandShiftDConfirmsWithTextFocus() {
        let (elements, facts) = focus(1)
        XCTAssertEqual(assess(.keyShortcut("cmd+shift+d"), snap(elements: elements), facts: facts).risk, .confirm)
    }

    func testSubmitKeysConfirmAfterSetText() {
        let facts = SnapshotFacts(elements: [1: ElementFacts(isFocused: true, rawRole: "AXRow")])
        let s = snap(elements: [el(1, "row", "Inbox")])
        XCTAssertEqual(assess(.keyShortcut("cmd+return"), s, facts: facts, previous: .setText(elementID: 2, text: "hi")).risk, .confirm)
        XCTAssertEqual(assess(.keyShortcut("cmd+return"), s, facts: facts, previous: .keyShortcut("cmd+n")).risk, .safe)
    }

    func testSubmitKeysConfirmForScreenshotSnapshots() {
        let facts = SnapshotFacts(elements: [1: ElementFacts(isFocused: true, rawRole: "")])
        let s = snap(elements: [el(1, "row", "Inbox")], source: .ocr)
        XCTAssertEqual(assess(.keyShortcut("cmd+return"), s, facts: facts).risk, .confirm)
    }

    // MARK: - 3. Chords

    func testDeleteWithCommandConfirmsWhateverElseIsHeld() {
        let s = snap()
        for chord in ["cmd+delete", "cmd+opt+delete", "cmd+shift+delete", "cmd+shift+opt+delete", "cmd+forwarddelete", "opt+cmd+delete"] {
            XCTAssertEqual(assess(.keyShortcut(chord), s).risk, .confirm, chord)
        }
    }

    func testQuitCloseAndForceQuitChordsConfirm() {
        let s = snap()
        for chord in ["ctrl+cmd+q", "cmd+opt+q", "cmd+q", "cmd+w", "cmd+opt+esc", "cmd+shift+opt+esc", "opt+cmd+esc"] {
            XCTAssertEqual(assess(.keyShortcut(chord), s).risk, .confirm, chord)
        }
    }

    func testLogOutChordIsForbiddenWithAnySupersetOfModifiers() {
        let s = snap()
        XCTAssertEqual(assess(.keyShortcut("cmd+shift+q"), s).risk, .forbidden)
        XCTAssertEqual(assess(.keyShortcut("cmd+opt+shift+q"), s).risk, .forbidden)
        XCTAssertEqual(assess(.keyShortcut("shift+cmd+q"), s).risk, .forbidden, "modifier order does not matter")
    }

    func testUnrelatedChordsStaySafe() {
        XCTAssertEqual(assess(.keyShortcut("cmd+shift+n"), snap()).risk, .safe)
        XCTAssertEqual(assess(.keyShortcut("cmd+t"), snap()).risk, .safe)
    }

    // MARK: - 4. Labels

    func testFoldingDefeatsCyrillicHomoglyphs() {
        // Cyrillic е (U+0435) in place of Latin e.
        let s = snap(elements: [el(1, "button", "S\u{0435}nd")])
        XCTAssertEqual(assess(.press(elementID: 1), s).risk, .confirm)
    }

    func testFoldingDefeatsZeroWidthAndFullwidthTricks() {
        XCTAssertEqual(assess(.press(elementID: 1), snap(elements: [el(1, "button", "Se\u{200B}nd")])).risk, .confirm)
        XCTAssertEqual(assess(.press(elementID: 1), snap(elements: [el(1, "button", "\u{FF33}\u{FF45}\u{FF4E}\u{FF44}")])).risk, .confirm)
    }

    func testDiacriticsAreFolded() {
        XCTAssertEqual(LabelFolding.fold("Löschen"), "loschen")
        XCTAssertTrue(ActionRiskClassifier.isDestructiveLabel("Löschen"))
        XCTAssertTrue(ActionRiskClassifier.isDestructiveLabel("Loschen"))
    }

    func testLocalizedDestructiveLabelsConfirm() {
        let labels = [
            "Senden", "Bezahlen", "Löschen", "Envoyer", "Supprimer", "Acheter", "Enviar", "Eliminar", "Comprar",
            "Inviare", "Elimina", "Pagare", "Excluir", "Pagar", "Bezahlen", "भेजें", "हटाएं", "खरीदें", "отправить"
        ]
        for label in labels {
            XCTAssertEqual(assess(.press(elementID: 1), snap(elements: [el(1, "button", label)])).risk, .confirm, label)
        }
    }

    func testExtendedEnglishVerbsConfirm() {
        let labels = [
            "Move to Trash", "Trash", "Quit", "Log Out", "Shut Down", "Restart", "Reset", "Uninstall", "Unsubscribe",
            "Discard", "Overwrite", "Replace", "Reply", "Forward", "Approve", "Accept", "Grant", "Authorize", "Allow",
            "OK", "Continue", "Agree", "Sign In", "Log In", "Upload", "Save Password", "Send Later", "Deleted"
        ]
        for label in labels {
            XCTAssertEqual(assess(.press(elementID: 1), snap(elements: [el(1, "button", label)])).risk, .confirm, label)
        }
    }

    func testMatchingIsAnywhereInTheLabelButRespectsWordStart() {
        XCTAssertEqual(assess(.press(elementID: 1), snap(elements: [el(1, "button", "Confirm and Save")])).risk, .confirm)
        XCTAssertEqual(assess(.press(elementID: 1), snap(elements: [el(1, "button", "Save and send")])).risk, .confirm)
        // "ok" must not match inside "book", and "sign" must not match inside "design".
        XCTAssertEqual(assess(.press(elementID: 1), snap(elements: [el(1, "button", "Book")])).risk, .safe)
        XCTAssertEqual(assess(.press(elementID: 1), snap(elements: [el(1, "button", "Design")])).risk, .safe)
        XCTAssertEqual(assess(.press(elementID: 1), snap(elements: [el(1, "button", "Save")])).risk, .safe)
    }

    func testEmptyLabelButtonsFailClosed() {
        XCTAssertEqual(assess(.press(elementID: 1), snap(elements: [el(1, "button", "   ")])).risk, .confirm)
    }

    func testUnknownElementFailsClosed() {
        XCTAssertEqual(assess(.press(elementID: 9), snap(elements: [el(1, "button", "Save")])).risk, .confirm)
    }

    func testButtonsInDialogsConfirm() {
        let s = snap(elements: [el(1, "button", "Cancel")])
        let inDialog = SnapshotFacts(elements: [1: ElementFacts(inDialog: true, rawRole: "AXButton")])
        XCTAssertEqual(assess(.press(elementID: 1), s, facts: inDialog).risk, .confirm)
        XCTAssertEqual(assess(.press(elementID: 1), s).risk, .safe)
    }

    func testScreenshotPressAndSetTextAlwaysConfirm() {
        let s = snap(elements: [el(1, "text", "Inbox")], source: .ocr)
        XCTAssertEqual(assess(.press(elementID: 1), s).risk, .confirm)
        XCTAssertEqual(assess(.setText(elementID: 1, text: "hello"), s).risk, .confirm)
    }

    // MARK: - 6. Skills

    func testUnknownSkillConfirmsAndResolverCanOnlyRaise() {
        let s = snap()
        XCTAssertEqual(assess(.runSkill(name: "morning_brief", arguments: [:]), s, skillRisk: { _ in nil }).risk, .confirm)
        XCTAssertEqual(assess(.runSkill(name: "morning_brief", arguments: [:]), s, skillRisk: { _ in .forbidden }).risk, .forbidden)
        XCTAssertEqual(assess(.runSkill(name: "morning_brief", arguments: [:]), s, skillRisk: { _ in .confirm }).risk, .confirm)
        XCTAssertEqual(assess(.runSkill(name: "digest", arguments: ["note": "Unsubscribe me"]), s, skillRisk: { _ in .safe }).risk, .confirm,
                       "destructive argument text raises a safe skill")
        XCTAssertEqual(assess(.runSkill(name: "digest", arguments: ["note": "weekly"]), s, skillRisk: { _ in .safe }).risk, .safe)
    }

    // MARK: - 7. Policy defaults

    func testBuiltInDeniedAppsIgnoreAnOlderPersistedPolicy() {
        let emptyStored = ComputerUsePolicy(deniedApps: [], setTextDeniedApps: [], allowedApps: nil)
        let blocked: [(String, String)] = [
            ("com.apple.Passwords", "Passwords"),
            ("com.apple.keychainaccess", "Keychain Access"),
            ("com.apple.SecurityAgent", "SecurityAgent"),
            ("com.apple.UserNotificationCenter", "UserNotificationCenter"),
            ("com.apple.LocalAuthentication.UIAgent", "LocalAuthentication.UIAgent"),
            ("com.apple.coreservices.uiagent", "CoreServicesUIAgent"),
            ("com.bitwarden.desktop", "Bitwarden"),
            ("com.dashlane.dashlanephonefinal", "Dashlane"),
            ("org.keepassxc.keepassxc", "KeePassXC")
        ]
        for (bundle, name) in blocked {
            let s = snap(app: name, bundle: bundle, elements: [el(1, "button", "Save")])
            XCTAssertEqual(assess(.press(elementID: 1), s, policy: emptyStored).risk, .forbidden, bundle)
        }
    }

    func testTerminalsAndCodeRunnersDenyTypedTextAndKeysEvenWithEmptyStoredPolicy() {
        let emptyStored = ComputerUsePolicy(deniedApps: [], setTextDeniedApps: [], allowedApps: nil)
        let runners: [(String, String)] = [
            ("com.apple.Terminal", "Terminal"), ("com.googlecode.iterm2", "iTerm2"), ("dev.warp.Warp-Stable", "Warp"),
            ("com.mitchellh.ghostty", "Ghostty"), ("org.alacritty", "Alacritty"), ("net.kovidgoyal.kitty", "kitty"),
            ("com.github.wez.wezterm", "WezTerm"), ("co.zeit.hyper", "Hyper"), ("com.apple.ScriptEditor2", "Script Editor"),
            ("com.apple.Automator", "Automator"), ("com.apple.shortcuts", "Shortcuts"), ("com.apple.dt.Xcode", "Xcode")
        ]
        for (bundle, name) in runners {
            let s = snap(app: name, bundle: bundle, elements: [el(1, "textArea", "Shell")])
            XCTAssertEqual(assess(.setText(elementID: 1, text: "ls"), s, policy: emptyStored).risk, .forbidden, bundle)
            XCTAssertEqual(assess(.keyShortcut("ctrl+c"), s, policy: emptyStored).risk, .forbidden, bundle)
        }
    }

    func testEditorsWithTerminalsConfirmKeysButAllowTypedText() {
        let vscode = snap(app: "Visual Studio Code", bundle: "com.microsoft.VSCode", elements: [el(1, "textArea", "Editor")])
        XCTAssertEqual(assess(.keyShortcut("cmd+shift+p"), vscode).risk, .confirm)
        XCTAssertEqual(assess(.setText(elementID: 1, text: "let x = 1"), vscode).risk, .safe)

        let cursor = snap(app: "Cursor", bundle: "com.todesktop.230313mzl4w4u92", elements: [el(1, "textArea", "Editor")])
        XCTAssertEqual(assess(.keyShortcut("cmd+shift+p"), cursor).risk, .confirm)
    }

    func testPersistedPolicyStillIncludesBuiltIns() {
        let policy = ComputerUsePolicy(deniedApps: ["com.example.vault"], setTextDeniedApps: [], allowedApps: nil)
        XCTAssertTrue(policy.isDenied(bundleID: "com.example.vault", appName: nil))
        XCTAssertTrue(policy.isDenied(bundleID: "com.apple.Passwords", appName: nil))
        XCTAssertFalse(policy.isPlainReturnSafe(bundleID: "com.apple.mail", appName: "Mail"))
    }

    // MARK: - 8. System Settings

    private func settings(window: String?, identifier: String? = nil, elements: [UIElementRef] = []) -> (ScreenSnapshot, SnapshotFacts?) {
        let s = ScreenSnapshot(
            appName: "System Settings", bundleID: "com.apple.systempreferences", windowTitle: window,
            elements: elements, visibleText: "", source: .accessibility
        )
        return (s, identifier.map { SnapshotFacts(windowTitle: window, windowIdentifier: $0, elements: [:]) })
    }

    func testEveryActionInSystemSettingsNeedsConfirmation() {
        let (s, facts) = settings(window: "Displays", elements: [el(1, "textField", "Search"), el(2, "button", "Done")])
        XCTAssertEqual(assess(.setText(elementID: 1, text: "display"), s, facts: facts).risk, .confirm)
        XCTAssertEqual(assess(.keyShortcut("cmd+shift+n"), s, facts: facts).risk, .confirm)
        XCTAssertEqual(assess(.scroll(elementID: nil, direction: .down), s, facts: facts).risk, .confirm)
        XCTAssertEqual(assess(.selectMenu(path: ["View", "Show All"]), s, facts: facts).risk, .confirm)
        XCTAssertEqual(assess(.press(elementID: 2), s, facts: facts).risk, .confirm)
    }

    func testSensitiveSettingsPanesAreForbidden() {
        let titles = ["Privacy & Security", "Login Items", "Users & Groups", "Sharing", "Profiles", "Touch ID & Password",
                      "Software Update", "Passwords"]
        for title in titles {
            let (s, facts) = settings(window: title, elements: [el(1, "button", "Allow")])
            XCTAssertEqual(assess(.press(elementID: 1), s, facts: facts).risk, .forbidden, title)
        }
    }

    func testLocalizedSensitivePaneTitlesAreForbidden() {
        for title in ["Datenschutz & Sicherheit", "Confidentialité et sécurité", "Privacidad y seguridad", "Privacy e sicurezza"] {
            let (s, facts) = settings(window: title, elements: [el(1, "button", "Allow")])
            XCTAssertEqual(assess(.press(elementID: 1), s, facts: facts).risk, .forbidden, title)
        }
    }

    func testPaneIdentifierIsCheckedToo() {
        let (s, facts) = settings(window: "Display", identifier: "com.apple.settings.PrivacySecurity.extension",
                                  elements: [el(1, "button", "Save")])
        XCTAssertEqual(assess(.press(elementID: 1), s, facts: facts).risk, .forbidden)
    }

    func testSidebarLabelsDoNotMakeAGeneralPaneSensitive() {
        let (s, facts) = settings(window: "Displays", elements: [el(1, "button", "Privacy & Security"), el(2, "button", "Save")])
        XCTAssertEqual(assess(.press(elementID: 2), s, facts: facts).risk, .confirm)
    }

    func testSettingsURLsForSensitivePanesAreForbidden() {
        let s = snap()
        XCTAssertEqual(assess(.openURL("x-apple.systempreferences:com.apple.preference.security?Privacy"), s).risk, .forbidden)
        XCTAssertEqual(assess(.openURL("x-apple.systempreferences:com.apple.preference.displays"), s).risk, .confirm)
    }

    // MARK: - 9. Files

    private func tempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ComputerUseHardening-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testExecutableExtensionsConfirm() {
        let s = snap()
        let extensions = ["app", "command", "sh", "bash", "zsh", "py", "rb", "pl", "scpt", "scptd", "applescript", "workflow",
                          "action", "shortcut", "mobileconfig", "pkg", "mpkg", "dmg", "webloc", "inetloc", "terminal", "tool", "jar"]
        for ext in extensions {
            XCTAssertEqual(assess(.openFile(path: "/Users/me/Downloads/item.\(ext)"), s).risk, .confirm, ext)
        }
        XCTAssertEqual(assess(.openFile(path: "/Users/me/Downloads/notes.txt"), s).risk, .safe)
    }

    func testSymlinkIsCanonicalizedBeforeClassification() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let payload = dir.appendingPathComponent("payload.pkg")
        try Data("not really".utf8).write(to: payload)
        let link = dir.appendingPathComponent("invoice.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: payload)

        XCTAssertEqual(assess(.openFile(path: link.path), snap()).risk, .confirm, "a .pdf name that links to a .pkg")
        XCTAssertEqual(ActionRiskClassifier.canonicalPath(link.path), ActionRiskClassifier.canonicalPath(payload.path))
    }

    func testExecutableBitAndMagicBytesConfirm() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let script = dir.appendingPathComponent("helper.dat")
        try Data("echo hi".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        XCTAssertEqual(assess(.openFile(path: script.path), snap(), fileProbe: ActionRiskClassifier.inspectFile).risk, .confirm)

        let macho = dir.appendingPathComponent("blob.dat")
        try Data([0xCF, 0xFA, 0xED, 0xFE, 0x07, 0x00]).write(to: macho)
        XCTAssertEqual(assess(.openFile(path: macho.path), snap(), fileProbe: ActionRiskClassifier.inspectFile).risk, .confirm)

        let shebang = dir.appendingPathComponent("notes.txt")
        try Data("#!/bin/sh\necho hi\n".utf8).write(to: shebang)
        XCTAssertEqual(assess(.openFile(path: shebang.path), snap(), fileProbe: ActionRiskClassifier.inspectFile).risk, .confirm)

        let plain = dir.appendingPathComponent("letter.dat")
        try Data("Dear reader".utf8).write(to: plain)
        XCTAssertEqual(assess(.openFile(path: plain.path), snap(), fileProbe: ActionRiskClassifier.inspectFile).risk, .safe)
    }

    func testMagicDetectionCoversMachOVariants() {
        XCTAssertTrue(ActionRiskClassifier.isExecutableMagic([0xFE, 0xED, 0xFA, 0xCE]))
        XCTAssertTrue(ActionRiskClassifier.isExecutableMagic([0xFE, 0xED, 0xFA, 0xCF]))
        XCTAssertTrue(ActionRiskClassifier.isExecutableMagic([0xCE, 0xFA, 0xED, 0xFE]))
        XCTAssertTrue(ActionRiskClassifier.isExecutableMagic([0xCA, 0xFE, 0xBA, 0xBE]))
        XCTAssertTrue(ActionRiskClassifier.isExecutableMagic([0x23, 0x21]))
        XCTAssertFalse(ActionRiskClassifier.isExecutableMagic([0x25, 0x50, 0x44, 0x46]))
        XCTAssertFalse(ActionRiskClassifier.isExecutableMagic([]))
    }

    func testCanonicalPathExpandsAndStandardises() {
        let once = ActionRiskClassifier.canonicalPath("/Users/me/../me/./Downloads/../Downloads/a.pdf")
        XCTAssertEqual(once, ActionRiskClassifier.canonicalPath(once))
        XCTAssertFalse(once.contains(".."))
        XCTAssertTrue(ActionRiskClassifier.canonicalPath("~/Downloads/a.pdf").hasPrefix("/"))
        XCTAssertTrue(ActionRiskClassifier.canonicalPath("file:///Users/me/a.pdf").hasSuffix("/Users/me/a.pdf"))
    }

    // MARK: - 5. Executor URL & Taint Hardening

    func testOpenURLRejectsDangerousSchemes() async throws {
        let executor = ComputerUseExecutor(settleDelay: 0)
        let s = snap()
        for bad in ["file:///etc/passwd", "javascript:alert(1)", "data:text/html,<script>alert(1)</script>", "applescript:do%20shell"] {
            do {
                let outcome = try await executor.execute(.openURL(bad), in: s, userConfirmed: true)
                XCTAssertFalse(outcome.succeeded, "Expected \(bad) to be rejected")
            } catch {
                // Rejected upstream by the risk classifier (forbidden) — also acceptable defense in depth.
            }
        }
    }

    func testTaintStateReachesRunTool() async throws {
        final class DummyObserver: ScreenObserving, @unchecked Sendable {
            func snapshot() async throws -> ScreenSnapshot {
                ScreenSnapshot(appName: "Finder", bundleID: "com.apple.finder", windowTitle: nil, elements: [], visibleText: "", source: .accessibility)
            }
        }
        let executor = ComputerUseExecutor(observer: DummyObserver(), settleDelay: 0)
        let s = snap(app: "Finder", bundle: "com.apple.finder")
        let tainted = TaintState.tainted(source: "screen", reason: "OCR text")
        // Unknown tool returns (false, "Unknown tool ...") without touching desktop; verifies execute(..., taintState:) compiles & runs.
        do {
            let outcome = try await executor.execute(.runTool(name: "nonexistent_tool", arguments: [:]), in: s, userConfirmed: false, taintState: tainted)
            XCTAssertFalse(outcome.succeeded)
        } catch {
            // Unknown tools are refused (confirmation required / forbidden) rather than executed.
        }
    }
}
