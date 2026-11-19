@preconcurrency import ApplicationServices
import Foundation
import PearlCore
import XCTest
@testable import PearlTools

/// Live binding: target app checks, element re-reads, window fingerprints, and focus checks before typing.
/// A fake desktop stands in for NSWorkspace and AX. No test posts a real event: every case here is refused
/// before the executor reaches an input call.
final class ComputerUseLiveBindingTests: XCTestCase {

    // MARK: - Fakes

    private final class FakeLiveDesktop: LiveDesktop, @unchecked Sendable {
        var trusted = true
        var front: LiveApp?
        var activations: [String] = []
        var window: LiveWindow?
        var focused: LiveElementState?
        var liveElement: LiveElementState?

        func isAccessibilityTrusted() -> Bool { trusted }
        func frontmostApp() -> LiveApp? { front }
        func activate(bundleID: String) { activations.append(bundleID) }   // deliberately does not change `front`
        func frontWindow(pid: pid_t) -> LiveWindow? { window }
        func focusedElement(pid: pid_t) -> LiveElementState? { focused }
        func state(of node: AXUIElement) -> LiveElementState {
            liveElement ?? LiveElementState(node: node, role: "", subrole: "", label: "", enabled: false, frame: nil)
        }
    }

    private struct NoObserver: ScreenObserving {
        func snapshot() async throws -> ScreenSnapshot { throw ComputerUseError.snapshotUnavailable("test") }
    }

    private func makeExecutor(_ live: FakeLiveDesktop, policy: ComputerUsePolicy = .defaultPolicy) -> ComputerUseExecutor {
        ComputerUseExecutor(
            observer: NoObserver(),
            policy: policy,
            skillRunner: nil,
            policyEngine: PolicyEngine.shared,
            fileValidator: FilesystemPermissionManager.shared,
            settleDelay: 0,
            skillRisk: nil,
            live: live
        )
    }

    private func element(_ id: Int, _ role: String, _ label: String) -> UIElementRef {
        UIElementRef(id: id, role: role, label: label, value: nil, isEnabled: true, isSecure: false, frame: nil)
    }

    private func snapshot(bundle: String = "com.apple.mail", source: ScreenSnapshot.Source = .accessibility, elements: [UIElementRef]) -> ScreenSnapshot {
        ScreenSnapshot(appName: "Mail", bundleID: bundle, windowTitle: "Inbox", elements: elements, visibleText: "", source: source)
    }

    private func expectStale(_ work: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await work()
            XCTFail("expected staleSnapshot", file: file, line: line)
        } catch ComputerUseError.staleSnapshot {
            // expected
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
    }

    // MARK: - 1. Target binding

    func testInputIsRefusedWhenTheLiveFrontmostAppIsNotTheSnapshotApp() async {
        let live = FakeLiveDesktop()
        live.front = LiveApp(bundleID: "com.example.other", pid: 4242, name: "Other")
        let snap = snapshot(elements: [element(1, "button", "Archive")])
        SnapshotRegistry.shared.register(snapshot: snap, targets: [:])

        await expectStale {
            _ = try await self.makeExecutor(live).execute(.keyShortcut("cmd+shift+n"), in: snap, userConfirmed: false)
        }
        XCTAssertEqual(live.activations, ["com.apple.mail"], "the executor tries to activate the snapshot app first")
    }

    func testInputIsRefusedWhenThereIsNoBundleOnTheSnapshot() async {
        let live = FakeLiveDesktop()
        live.front = LiveApp(bundleID: nil, pid: 1, name: "Unknown")
        let snap = ScreenSnapshot(appName: "Unknown", bundleID: nil, windowTitle: nil, elements: [], visibleText: "", source: .accessibility)
        await expectStale {
            _ = try await self.makeExecutor(live).execute(.keyShortcut("cmd+shift+n"), in: snap, userConfirmed: false)
        }
    }

    func testAccessibilityNotTrustedStopsInputBeforeAnyEvent() async {
        let live = FakeLiveDesktop()
        live.trusted = false
        live.front = LiveApp(bundleID: "com.apple.mail", pid: 1, name: "Mail")
        let snap = snapshot(elements: [element(1, "button", "Archive")])
        do {
            _ = try await makeExecutor(live).execute(.keyShortcut("cmd+shift+n"), in: snap, userConfirmed: false)
            XCTFail("expected accessibilityNotTrusted")
        } catch ComputerUseError.accessibilityNotTrusted {
            // expected
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testLivePolicyIsRecheckedAgainstTheLiveBundle() {
        let policy = ComputerUsePolicy.defaultPolicy
        XCTAssertThrowsError(try ComputerUseExecutor.recheckPolicy(
            .press(elementID: 1), live: LiveApp(bundleID: "com.apple.Passwords", pid: 1, name: "Passwords"), policy: policy
        ))
        XCTAssertThrowsError(try ComputerUseExecutor.recheckPolicy(
            .setText(elementID: 1, text: "x"), live: LiveApp(bundleID: "com.apple.Terminal", pid: 1, name: "Terminal"), policy: policy
        ))
        XCTAssertThrowsError(try ComputerUseExecutor.recheckPolicy(
            .keyShortcut("ctrl+c"), live: LiveApp(bundleID: "com.apple.Terminal", pid: 1, name: "Terminal"), policy: policy
        ))
        XCTAssertNoThrow(try ComputerUseExecutor.recheckPolicy(
            .press(elementID: 1), live: LiveApp(bundleID: "com.apple.mail", pid: 1, name: "Mail"), policy: policy
        ))
        let allowlist = ComputerUsePolicy(deniedApps: [], setTextDeniedApps: [], allowedApps: ["com.example.notes"])
        XCTAssertThrowsError(try ComputerUseExecutor.recheckPolicy(
            .press(elementID: 1), live: LiveApp(bundleID: "com.apple.mail", pid: 1, name: "Mail"), policy: allowlist
        ))
    }

    // MARK: - 5. Stale elements

    func testLiveElementMatchesOnlyWhenRoleSubroleLabelAndEnabledStillMatch() {
        let target = ElementTarget(kind: .accessibility(AXUIElementCreateApplication(getpid())), label: "Save",
                                   rawRole: "AXButton", rawSubrole: "", enabled: true)
        func live(role: String = "AXButton", subrole: String = "", label: String = "Save", enabled: Bool = true) -> LiveElementState {
            LiveElementState(node: nil, role: role, subrole: subrole, label: label, enabled: enabled, frame: nil)
        }
        XCTAssertTrue(ComputerUseExecutor.liveMatches(target: target, live: live()))
        XCTAssertTrue(ComputerUseExecutor.liveMatches(target: target, live: live(label: "save")), "case and folding are normalised")
        XCTAssertFalse(ComputerUseExecutor.liveMatches(target: target, live: live(label: "Delete")))
        XCTAssertFalse(ComputerUseExecutor.liveMatches(target: target, live: live(role: "AXMenuItem")))
        XCTAssertFalse(ComputerUseExecutor.liveMatches(target: target, live: live(subrole: "AXSecureTextField")))
        XCTAssertFalse(ComputerUseExecutor.liveMatches(target: target, live: live(enabled: false)))
    }

    func testPressRefusedWhenLiveElementNoLongerMatchesTheSnapshot() async {
        let live = FakeLiveDesktop()
        live.front = LiveApp(bundleID: "com.apple.mail", pid: 1, name: "Mail")
        // The live element now reads "Delete" where the snapshot recorded "Save".
        live.liveElement = LiveElementState(node: nil, role: "AXButton", subrole: "", label: "Delete", enabled: true, frame: nil)
        let node = AXUIElementCreateApplication(getpid())
        let snap = snapshot(elements: [element(1, "button", "Save")])
        SnapshotRegistry.shared.register(
            snapshot: snap,
            targets: [1: ElementTarget(kind: .accessibility(node), label: "Save", rawRole: "AXButton", rawSubrole: "", enabled: true)]
        )
        await expectStale {
            _ = try await self.makeExecutor(live).execute(.press(elementID: 1), in: snap, userConfirmed: false)
        }
    }

    // MARK: - OCR window fingerprint

    private func windowFacts(title: String? = "Inbox", identifier: String? = "main", frame: CGRect = CGRect(x: 0, y: 25, width: 900, height: 700)) -> SnapshotFacts {
        SnapshotFacts(windowTitle: title, windowIdentifier: identifier,
                      windowFrame: CGRectCodable(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height))
    }

    func testWindowFingerprintMatchesOnlyWhenTitleIdentifierAndFrameAreUnchanged() {
        let facts = windowFacts()
        let same = LiveWindow(title: "Inbox", identifier: "main", frame: CGRectCodable(x: 0, y: 25, width: 900, height: 700))
        XCTAssertTrue(ComputerUseExecutor.windowMatches(facts: facts, live: same))
        XCTAssertFalse(ComputerUseExecutor.windowMatches(facts: facts, live: nil))
        XCTAssertFalse(ComputerUseExecutor.windowMatches(facts: facts, live: LiveWindow(title: "Compose", identifier: "main", frame: same.frame)))
        XCTAssertFalse(ComputerUseExecutor.windowMatches(facts: facts, live: LiveWindow(title: "Inbox", identifier: "other", frame: same.frame)))
        XCTAssertFalse(ComputerUseExecutor.windowMatches(facts: facts, live: LiveWindow(title: "Inbox", identifier: "main",
                                                                                      frame: CGRectCodable(x: 40, y: 25, width: 900, height: 700))))
        XCTAssertFalse(ComputerUseExecutor.windowMatches(facts: windowFacts(frame: .zero), live: LiveWindow(title: "Inbox", identifier: "main", frame: nil)),
                       "a window with no frame cannot be verified")
    }

    func testScreenshotPressRefusedWhenTheWindowChangedSinceTheSnapshot() async {
        let live = FakeLiveDesktop()
        live.front = LiveApp(bundleID: "com.apple.mail", pid: 1, name: "Mail")
        live.window = LiveWindow(title: "Compose", identifier: "main", frame: CGRectCodable(x: 0, y: 25, width: 900, height: 700))
        let snap = snapshot(source: .ocr, elements: [element(1, "text", "Send now")])
        SnapshotRegistry.shared.register(
            snapshot: snap,
            targets: [1: ElementTarget(kind: .ocr(CGRect(x: 100, y: 100, width: 80, height: 20)), label: "Send now")],
            facts: windowFacts()
        )
        await expectStale {
            _ = try await self.makeExecutor(live).execute(.press(elementID: 1), in: snap, userConfirmed: true)
        }
    }

    // MARK: - 10. Typing fallback focus

    func testFallbackRefusesWhenNothingHasFocus() {
        let violation = ComputerUseExecutor.fallbackFocusViolation(focused: nil, target: nil, clickPoint: nil, staleID: 1)
        XCTAssertEqual(violation, .eventFailed("no focused control to type into"))
    }

    func testFallbackRefusesSecureFocus() {
        let secure = LiveElementState(node: nil, role: "AXTextField", subrole: "AXSecureTextField", label: "", enabled: true, frame: nil)
        XCTAssertEqual(ComputerUseExecutor.fallbackFocusViolation(focused: secure, target: nil, clickPoint: nil, staleID: 1),
                       .forbidden("Pearl never types into secure fields."))
    }

    func testFallbackRequiresTheTargetElementToHoldFocus() {
        let target = AXUIElementCreateApplication(getpid())
        let other = AXUIElementCreateApplication(1)
        let wrong = LiveElementState(node: other, role: "AXTextField", subrole: "", label: "", enabled: true, frame: nil)
        XCTAssertEqual(ComputerUseExecutor.fallbackFocusViolation(focused: wrong, target: target, clickPoint: nil, staleID: 7),
                       .staleSnapshot(7))

        let right = LiveElementState(node: target, role: "AXTextField", subrole: "", label: "", enabled: true, frame: nil)
        XCTAssertNil(ComputerUseExecutor.fallbackFocusViolation(focused: right, target: target, clickPoint: nil, staleID: 7))

        let unknownNode = LiveElementState(node: nil, role: "AXTextField", subrole: "", label: "", enabled: true, frame: nil)
        XCTAssertEqual(ComputerUseExecutor.fallbackFocusViolation(focused: unknownNode, target: target, clickPoint: nil, staleID: 7),
                       .staleSnapshot(7))
    }

    func testScreenshotFallbackRequiresFocusUnderTheClickedPoint() {
        let field = CGRect(x: 100, y: 100, width: 200, height: 30)
        let focused = LiveElementState(node: nil, role: "AXTextField", subrole: "", label: "", enabled: true, frame: field)
        XCTAssertNil(ComputerUseExecutor.fallbackFocusViolation(focused: focused, target: nil, clickPoint: CGPoint(x: 150, y: 110), staleID: 1))
        XCTAssertEqual(ComputerUseExecutor.fallbackFocusViolation(focused: focused, target: nil, clickPoint: CGPoint(x: 600, y: 600), staleID: 1),
                       .eventFailed("focus moved away from the clicked field"))
    }

    // MARK: - Canonical open path

    func testExecutorAssessesSymlinksByTheirTarget() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LiveBinding-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let payload = dir.appendingPathComponent("setup.pkg")
        try Data("x".utf8).write(to: payload)
        let link = dir.appendingPathComponent("report.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: payload)

        let executor = ComputerUseExecutor(policy: .defaultPolicy)
        let snap = snapshot(elements: [])
        XCTAssertEqual(executor.assess(.openFile(path: link.path), in: snap).risk, .confirm)
        XCTAssertEqual(ComputerUseExecutor.canonicalized(.openFile(path: link.path)),
                       .openFile(path: ActionRiskClassifier.canonicalPath(payload.path)))
    }
}
