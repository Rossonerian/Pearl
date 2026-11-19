import Foundation
import PearlCore
import XCTest
@testable import PearlTools

final class ComputerUseRiskTests: XCTestCase {

    // MARK: - Helpers

    private func element(_ id: Int, _ role: String, _ label: String, secure: Bool = false, enabled: Bool = true) -> UIElementRef {
        UIElementRef(id: id, role: role, label: label, value: nil, isEnabled: enabled, isSecure: secure, frame: nil)
    }

    private func snapshot(
        app: String = "Mail",
        bundle: String? = "com.apple.mail",
        window: String? = nil,
        elements: [UIElementRef] = []
    ) -> ScreenSnapshot {
        ScreenSnapshot(appName: app, bundleID: bundle, windowTitle: window, elements: elements, visibleText: "", source: .accessibility)
    }

    private func assess(_ action: AgentAction, _ snap: ScreenSnapshot, policy: ComputerUsePolicy = .defaultPolicy,
                        toolInfo: (String) -> ToolRiskInfo? = { _ in nil },
                        skillRisk: (String) -> ActionRisk? = { _ in .safe }) -> RiskAssessment {
        ActionRiskClassifier.assess(action: action, snapshot: snap, appBundleID: snap.bundleID, policy: policy,
                                    toolInfo: toolInfo, skillRisk: skillRisk)
    }

    // MARK: - Secure and credential entry

    func testSecureFieldTypingIsForbidden() {
        let snap = snapshot(elements: [element(1, "textField", "Notes", secure: true)])
        XCTAssertEqual(assess(.setText(elementID: 1, text: "hunter2"), snap).risk, .forbidden)
    }

    func testPasswordLabelIsForbidden() {
        let snap = snapshot(elements: [element(1, "textField", "Account password")])
        XCTAssertEqual(assess(.setText(elementID: 1, text: "anything"), snap).risk, .forbidden)
    }

    func testPinLabelIsForbiddenButShippingIsNot() {
        let pin = snapshot(elements: [element(1, "textField", "Enter PIN")])
        XCTAssertEqual(assess(.setText(elementID: 1, text: "1234"), pin).risk, .forbidden)

        let shipping = snapshot(elements: [element(1, "textField", "Shipping address")])
        XCTAssertEqual(assess(.setText(elementID: 1, text: "12 High St"), shipping).risk, .safe)
    }

    func testCardNumberTextIsForbiddenWhateverTheField() {
        let snap = snapshot(elements: [element(1, "textField", "Message")])
        XCTAssertEqual(assess(.setText(elementID: 1, text: "4111 1111 1111 1111"), snap).risk, .forbidden)
        XCTAssertEqual(assess(.setText(elementID: 1, text: "4111-1111-1111-1111"), snap).risk, .forbidden)
    }

    func testLuhnInvalidDigitsAreNotCardNumbers() {
        let snap = snapshot(elements: [element(1, "textField", "Message")])
        XCTAssertEqual(assess(.setText(elementID: 1, text: "4111 1111 1111 1112"), snap).risk, .safe)
        XCTAssertFalse(ActionRiskClassifier.containsLuhnValidCardNumber("order 12345"))
    }

    func testCVVNeedsCVVLabel() {
        let cvv = snapshot(elements: [element(1, "textField", "CVV")])
        XCTAssertEqual(assess(.setText(elementID: 1, text: "123"), cvv).risk, .forbidden)

        let quantity = snapshot(elements: [element(1, "textField", "Quantity")])
        XCTAssertEqual(assess(.setText(elementID: 1, text: "123"), quantity).risk, .safe)
    }

    func testIBANIsForbidden() {
        let snap = snapshot(elements: [element(1, "textField", "Message")])
        XCTAssertEqual(assess(.setText(elementID: 1, text: "DE89 3704 0044 0532 0130 00"), snap).risk, .forbidden)
    }

    func testSettingsPrivacyPaneIsForbidden() {
        let snap = ScreenSnapshot(
            appName: "System Settings",
            bundleID: "com.apple.systempreferences",
            windowTitle: "Privacy & Security",
            elements: [element(1, "button", "Accessibility")],
            visibleText: "",
            source: .accessibility
        )
        XCTAssertEqual(assess(.press(elementID: 1), snap).risk, .forbidden)
    }

    func testSettingsGeneralPaneNeedsConfirmationNotForbidden() {
        let snap = ScreenSnapshot(
            appName: "System Settings",
            bundleID: "com.apple.systempreferences",
            windowTitle: "Displays",
            elements: [element(1, "button", "Save")],
            visibleText: "",
            source: .accessibility
        )
        XCTAssertEqual(assess(.press(elementID: 1), snap).risk, .confirm)
    }

    // MARK: - Confirm-level actions

    func testSendButtonNeedsConfirmation() {
        let snap = snapshot(elements: [element(1, "button", "Send")])
        XCTAssertEqual(assess(.press(elementID: 1), snap).risk, .confirm)
    }

    func testSaveButtonIsSafe() {
        let snap = snapshot(elements: [element(1, "button", "Save")])
        XCTAssertEqual(assess(.press(elementID: 1), snap).risk, .safe)
    }

    func testDestructiveLabelsAcrossVerbs() {
        for label in ["Delete", "Empty Trash", "Pay now", "Buy", "Place Order", "Confirm", "Install", "Share"] {
            let snap = snapshot(elements: [element(1, "button", label)])
            XCTAssertEqual(assess(.press(elementID: 1), snap).risk, .confirm, label)
        }
    }

    func testDeleteMenuNeedsConfirmation() {
        let snap = snapshot(app: "Finder", bundle: "com.apple.finder")
        XCTAssertEqual(assess(.selectMenu(path: ["File", "Delete"]), snap).risk, .confirm)
        XCTAssertEqual(assess(.selectMenu(path: ["File", "New Folder"]), snap).risk, .safe)
    }

    func testFileURLNeedsConfirmation() {
        let snap = snapshot()
        XCTAssertEqual(assess(.openURL("file:///etc/hosts"), snap).risk, .confirm)
    }

    func testHTTPSURLIsSafe() {
        let snap = snapshot()
        XCTAssertEqual(assess(.openURL("https://example.com/docs"), snap).risk, .safe)
    }

    func testJavascriptURLIsForbidden() {
        let snap = snapshot()
        XCTAssertEqual(assess(.openURL("javascript:alert(1)"), snap).risk, .forbidden)
    }

    func testExecutableFilesNeedConfirmation() {
        let snap = snapshot()
        XCTAssertEqual(assess(.openFile(path: "/Users/me/Downloads/setup.pkg"), snap).risk, .confirm)
        XCTAssertEqual(assess(.openFile(path: "/Users/me/Downloads/invoice.pdf"), snap).risk, .safe)
    }

    func testKeyShortcutRiskTiers() {
        let snap = snapshot()
        XCTAssertEqual(assess(.keyShortcut("cmd+opt+esc"), snap).risk, .confirm)
        XCTAssertEqual(assess(.keyShortcut("cmd+delete"), snap).risk, .confirm)
        XCTAssertEqual(assess(.keyShortcut("cmd+shift+q"), snap).risk, .forbidden)
        XCTAssertEqual(assess(.keyShortcut("cmd+shift+n"), snap).risk, .safe)
    }

    func testPlainReturnAlwaysNeedsConfirmationByDefault() {
        let snap = snapshot(elements: [element(1, "button", "Delete"), element(2, "button", "Cancel")])
        XCTAssertEqual(assess(.keyShortcut("return"), snap).risk, .confirm)
        XCTAssertEqual(assess(.keyShortcut("return"), snapshot(elements: [element(1, "button", "Save")])).risk, .confirm)
    }

    func testTerminalKeysAreForbidden() {
        let snap = snapshot(app: "Terminal", bundle: "com.apple.Terminal")
        XCTAssertEqual(assess(.keyShortcut("ctrl+c"), snap).risk, .forbidden)
    }

    func testRunToolUsesTierAndMetadata() {
        let snap = snapshot()
        let lookup: (String) -> ToolRiskInfo? = { name in
            switch name {
            case "read_thing": return ToolRiskInfo(tier: .t1Reversible, requiresConfirmation: false)
            case "write_thing": return ToolRiskInfo(tier: .t3WorkspaceChanges, requiresConfirmation: false)
            case "rename_thing": return ToolRiskInfo(tier: .t1Reversible, requiresConfirmation: true)
            default: return nil
            }
        }
        XCTAssertEqual(assess(.runTool(name: "read_thing", arguments: [:]), snap, toolInfo: lookup).risk, .safe)
        XCTAssertEqual(assess(.runTool(name: "write_thing", arguments: [:]), snap, toolInfo: lookup).risk, .confirm)
        XCTAssertEqual(assess(.runTool(name: "rename_thing", arguments: [:]), snap, toolInfo: lookup).risk, .confirm)
        XCTAssertEqual(assess(.runTool(name: "mystery", arguments: [:]), snap, toolInfo: lookup).risk, .confirm)
    }

    func testRunSkillWithDestructiveNameNeedsConfirmation() {
        let snap = snapshot()
        XCTAssertEqual(assess(.runSkill(name: "send_invoice", arguments: [:]), snap).risk, .confirm)
        XCTAssertEqual(assess(.runSkill(name: "morning_brief", arguments: ["city": "Lisbon"]), snap).risk, .safe)
        XCTAssertEqual(assess(.runSkill(name: "morning_brief", arguments: [:]), snap, skillRisk: { _ in nil }).risk, .confirm,
                       "an unresolvable skill is confirm")
    }

    // MARK: - Per-app policy

    func testKeychainAccessIsForbidden() {
        let snap = snapshot(app: "Keychain Access", bundle: "com.apple.keychainaccess", elements: [element(1, "button", "Save")])
        XCTAssertEqual(assess(.press(elementID: 1), snap).risk, .forbidden)
        XCTAssertEqual(assess(.openApp(name: "Keychain Access"), snapshot()).risk, .forbidden)
    }

    func testTerminalDeniesTypedTextAndKeys() {
        let snap = snapshot(app: "Terminal", bundle: "com.apple.Terminal", elements: [element(1, "textArea", "Shell")])
        XCTAssertEqual(assess(.setText(elementID: 1, text: "ls"), snap).risk, .forbidden)
        XCTAssertEqual(assess(.keyShortcut("cmd+t"), snap).risk, .forbidden)
    }

    func testAllowlistBlocksOtherApps() {
        let policy = ComputerUsePolicy(deniedApps: [], setTextDeniedApps: [], allowedApps: ["com.example.notes"])
        let snap = snapshot(bundle: "com.apple.mail", elements: [element(1, "button", "Archive")])
        XCTAssertEqual(assess(.press(elementID: 1), snap, policy: policy).risk, .forbidden)

        let allowedSnap = snapshot(app: "Notes", bundle: "com.example.notes", elements: [element(1, "button", "Archive")])
        XCTAssertEqual(assess(.press(elementID: 1), allowedSnap, policy: policy).risk, .safe)
    }

    func testPolicyRoundTripsThroughUserDefaults() {
        let suite = "ComputerUseRiskTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(ComputerUsePolicy.load(from: defaults), .defaultPolicy)

        let custom = ComputerUsePolicy(deniedApps: ["com.example.vault"], setTextDeniedApps: [], allowedApps: nil)
        custom.save(to: defaults)
        XCTAssertEqual(ComputerUsePolicy.load(from: defaults), custom)
        XCTAssertNotNil(defaults.data(forKey: "pearl.agent.appPolicy"))
    }

    // MARK: - Safe actions

    func testReadOnlyAndControlActionsAreSafe() {
        let snap = snapshot()
        XCTAssertEqual(assess(.openApp(name: "Calendar"), snap).risk, .safe)
        XCTAssertEqual(assess(.scroll(elementID: nil, direction: .down), snap).risk, .safe)
        XCTAssertEqual(assess(.wait(seconds: 1), snap).risk, .safe)
        XCTAssertEqual(assess(.ask(question: "Which file?"), snap).risk, .safe)
        XCTAssertEqual(assess(.done(summary: "Finished"), snap).risk, .safe)
        XCTAssertEqual(assess(.fail(reason: "Gave up"), snap).risk, .safe)
    }

    // MARK: - Executor gating (no events are posted: refusals happen before any input)

    func testExecutorRefusesForbiddenAndUnconfirmedActions() async {
        let executor = ComputerUseExecutor(policy: .defaultPolicy)
        let secure = snapshot(elements: [element(1, "textField", "Notes", secure: true)])
        do {
            _ = try await executor.execute(.setText(elementID: 1, text: "secret"), in: secure, userConfirmed: false)
            XCTFail("Expected forbidden")
        } catch let error as ComputerUseError {
            guard case .forbidden = error else { return XCTFail("Wrong error \(error)") }
        } catch {
            XCTFail("Unexpected error \(error)")
        }

        let send = snapshot(elements: [element(1, "button", "Send")])
        do {
            _ = try await executor.execute(.press(elementID: 1), in: send, userConfirmed: false)
            XCTFail("Expected confirmation required")
        } catch let error as ComputerUseError {
            guard case .confirmationRequired = error else { return XCTFail("Wrong error \(error)") }
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }
}
