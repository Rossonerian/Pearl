import AppKit
@preconcurrency import ApplicationServices
import Foundation
import PearlCore

/// Executes computer-use actions. Refuses forbidden actions, and refuses confirm-level actions unless the
/// runner passes `userConfirmed: true` after a human approved them.
///
/// Before any input is sent, the executor checks that the live frontmost app is still the snapshot's app,
/// that the live element still matches the snapshot entry, and (for screenshot targets) that the window
/// has not moved or changed. Any mismatch throws `ComputerUseError.staleSnapshot`.
public final class ComputerUseExecutor: ActionExecuting, @unchecked Sendable {
    private let observer: any ScreenObserving
    private let policy: ComputerUsePolicy
    private let skillRunner: (any SkillRunning)?
    private let policyEngine: PolicyEngine
    private let fileValidator: FilesystemPermissionManager
    private let settleNanoseconds: UInt64
    private let skillRisk: (@Sendable (String) -> ActionRisk?)?
    private let live: LiveDesktop

    private let lock = NSLock()
    private var lastAction: AgentAction?

    /// - `skillRisk`: resolves a Pearl skill name to its risk. The app plugs in `AgentSkillCatalog.shared`.
    ///   nil, or a nil result, means the skill is unknown and needs confirmation.
    public convenience init(
        observer: any ScreenObserving = AccessibilitySnapshotter(),
        policy: ComputerUsePolicy = .load(),
        skillRunner: (any SkillRunning)? = nil,
        policyEngine: PolicyEngine = .shared,
        fileValidator: FilesystemPermissionManager = .shared,
        settleDelay: TimeInterval = 0.25,
        skillRisk: (@Sendable (String) -> ActionRisk?)? = nil
    ) {
        self.init(
            observer: observer,
            policy: policy,
            skillRunner: skillRunner,
            policyEngine: policyEngine,
            fileValidator: fileValidator,
            settleDelay: settleDelay,
            skillRisk: skillRisk,
            live: SystemLiveDesktop()
        )
    }

    init(
        observer: any ScreenObserving,
        policy: ComputerUsePolicy,
        skillRunner: (any SkillRunning)?,
        policyEngine: PolicyEngine,
        fileValidator: FilesystemPermissionManager,
        settleDelay: TimeInterval,
        skillRisk: (@Sendable (String) -> ActionRisk?)?,
        live: LiveDesktop
    ) {
        self.observer = observer
        self.policy = policy
        self.skillRunner = skillRunner
        self.policyEngine = policyEngine
        self.fileValidator = fileValidator
        self.settleNanoseconds = UInt64(max(0, settleDelay) * 1_000_000_000)
        self.skillRisk = skillRisk
        self.live = live
        _ = FrontmostAppTracker.shared
    }

    // MARK: - ActionExecuting

    public func risk(of action: AgentAction, in snapshot: ScreenSnapshot) -> ActionRisk {
        assess(action, in: snapshot).risk
    }

    /// Same as `risk(of:in:)`, with the reason. Use it to explain a confirmation to the user.
    public func assess(_ action: AgentAction, in snapshot: ScreenSnapshot) -> RiskAssessment {
        assessment(for: Self.canonicalized(action), in: snapshot)
    }

    /// `userConfirmed` is true only when the human approved this exact .confirm action.
    /// .forbidden actions are refused always; .confirm actions are refused unless `userConfirmed` is true.
    public func execute(_ action: AgentAction, in snapshot: ScreenSnapshot, userConfirmed: Bool) async throws -> ActionOutcome {
        try await execute(action, in: snapshot, userConfirmed: userConfirmed, taintState: nil)
    }

    public func execute(_ action: AgentAction, in snapshot: ScreenSnapshot, userConfirmed: Bool, taintState: TaintState?) async throws -> ActionOutcome {
        let prepared = Self.canonicalized(action)
        let assessment = assessment(for: prepared, in: snapshot)
        switch assessment.risk {
        case .forbidden:
            throw ComputerUseError.forbidden(assessment.reason ?? "blocked by policy")
        case .confirm where !userConfirmed:
            throw ComputerUseError.confirmationRequired(assessment.reason ?? "this action")
        default:
            break
        }

        // Bind to the live target immediately before any input is sent.
        var pid: pid_t?
        if Self.interactsWithTarget(prepared) {
            pid = try await ensureLiveTarget(for: prepared, in: snapshot)
        }

        recordAction(prepared)
        let (succeeded, message) = try await perform(prepared, in: snapshot, userConfirmed: userConfirmed, taintState: taintState, pid: pid)

        var after: ScreenSnapshot?
        if observesScreen(prepared) {
            if settleNanoseconds > 0 { try? await Task.sleep(nanoseconds: settleNanoseconds) }
            after = try? await observer.snapshot()
        }
        return ActionOutcome(succeeded: succeeded, message: message, snapshotAfter: after)
    }

    // MARK: - Classification

    private func assessment(for action: AgentAction, in snapshot: ScreenSnapshot) -> RiskAssessment {
        let resolver: (String) -> ActionRisk? = skillRisk ?? { _ in nil }
        return ActionRiskClassifier.assess(
            action: action,
            snapshot: snapshot,
            appBundleID: snapshot.bundleID,
            policy: policy,
            previousAction: previousActionValue(),
            facts: SnapshotRegistry.shared.facts(for: snapshot),
            skillRisk: resolver
        )
    }

    /// Replaces a relative file path with its canonical form, so classification and opening agree.
    static func canonicalized(_ action: AgentAction) -> AgentAction {
        if case .openFile(let path) = action {
            return .openFile(path: ActionRiskClassifier.canonicalPath(path))
        }
        return action
    }

    static func interactsWithTarget(_ action: AgentAction) -> Bool {
        switch action {
        case .press, .setText, .selectMenu, .keyShortcut, .scroll: return true
        default: return false
        }
    }

    private func observesScreen(_ action: AgentAction) -> Bool {
        switch action {
        case .wait, .ask, .done, .fail: return false
        default: return true
        }
    }

    private func previousActionValue() -> AgentAction? {
        lock.lock()
        defer { lock.unlock() }
        return lastAction
    }

    private func recordAction(_ action: AgentAction) {
        lock.lock()
        defer { lock.unlock() }
        lastAction = action
    }

    // MARK: - Live target binding

    /// Activates the snapshot's app if needed, then requires it to be frontmost and still allowed by policy.
    /// Returns the live pid for targeted key events.
    private func ensureLiveTarget(for action: AgentAction, in snapshot: ScreenSnapshot) async throws -> pid_t {
        let staleID = Self.elementID(of: action) ?? 0
        guard live.isAccessibilityTrusted() else { throw ComputerUseError.accessibilityNotTrusted }
        guard let bundle = snapshot.bundleID, bundle != FrontmostAppTracker.ownBundleID else {
            throw ComputerUseError.staleSnapshot(staleID)
        }
        if live.frontmostApp()?.bundleID != bundle {
            live.activate(bundleID: bundle)
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        guard let front = live.frontmostApp(), front.bundleID == bundle else {
            throw ComputerUseError.staleSnapshot(staleID)
        }
        try Self.recheckPolicy(action, live: front, policy: policy)
        return front.pid
    }

    /// Re-runs the per-app policy against the live bundle, not the one in the snapshot.
    static func recheckPolicy(_ action: AgentAction, live app: LiveApp, policy: ComputerUsePolicy) throws {
        if policy.isDenied(bundleID: app.bundleID, appName: app.name) {
            throw ComputerUseError.forbidden("\(app.name) is on Pearl's denied app list.")
        }
        if !policy.isAllowed(bundleID: app.bundleID, appName: app.name) {
            throw ComputerUseError.forbidden("\(app.name) is not on Pearl's allowed app list.")
        }
        switch action {
        case .setText:
            if policy.isSetTextDenied(bundleID: app.bundleID, appName: app.name) {
                throw ComputerUseError.forbidden("Typing into \(app.name) is not allowed by Pearl's app policy.")
            }
        case .keyShortcut:
            if policy.isKeysDenied(bundleID: app.bundleID, appName: app.name) {
                throw ComputerUseError.forbidden("Keystrokes to \(app.name) are not allowed.")
            }
        default:
            break
        }
    }

    /// True when a live AX element still has the role, subrole, normalised label and enabled state
    /// recorded in the snapshot.
    static func liveMatches(target: ElementTarget, live: LiveElementState) -> Bool {
        live.role == target.rawRole
            && live.subrole == target.rawSubrole
            && LabelFolding.fold(LabelNormalizer.clean(live.label)) == LabelFolding.fold(target.label)
            && live.enabled == target.enabled
    }

    /// True when the live window still has the title, identifier and frame recorded with the snapshot.
    static func windowMatches(facts: SnapshotFacts, live window: LiveWindow?) -> Bool {
        guard let window, let expected = facts.windowFrame, let frame = window.frame else { return false }
        guard LabelNormalizer.clean(facts.windowTitle) == LabelNormalizer.clean(window.title) else { return false }
        guard facts.windowIdentifier == window.identifier else { return false }
        return abs(expected.x - frame.x) < 1 && abs(expected.y - frame.y) < 1
            && abs(expected.width - frame.width) < 1 && abs(expected.height - frame.height) < 1
    }

    /// Checks the live focus before the typing fallback. Returns the error to throw, or nil when typing may proceed.
    /// - `target`: the AX element that should have focus (nil for screenshot targets).
    /// - `clickPoint`: for screenshot targets, the point that was clicked; focus must still sit under it.
    static func fallbackFocusViolation(focused: LiveElementState?, target: AXUIElement?, clickPoint: CGPoint?, staleID: Int) -> ComputerUseError? {
        guard let focused else {
            return .eventFailed("no focused control to type into")
        }
        if focused.subrole == "AXSecureTextField" || focused.role == "AXSecureTextField" {
            return .forbidden("Pearl never types into secure fields.")
        }
        if let target {
            guard let node = focused.node, CFEqual(node, target) else {
                return .staleSnapshot(staleID)
            }
        }
        if let clickPoint {
            guard let frame = focused.frame, frame.insetBy(dx: -2, dy: -2).contains(clickPoint) else {
                return .eventFailed("focus moved away from the clicked field")
            }
        }
        return nil
    }

    /// Throws when the live window no longer matches the snapshot.
    private func verifyWindow(_ snapshot: ScreenSnapshot, pid: pid_t, staleID: Int) throws {
        guard let facts = SnapshotRegistry.shared.facts(for: snapshot),
              Self.windowMatches(facts: facts, live: live.frontWindow(pid: pid)) else {
            throw ComputerUseError.staleSnapshot(staleID)
        }
    }

    private static func elementID(of action: AgentAction) -> Int? {
        switch action {
        case .press(let id), .setText(let id, _): return id
        case .scroll(let id, _): return id
        default: return nil
        }
    }

    // MARK: - Dispatch

    private func perform(_ action: AgentAction, in snapshot: ScreenSnapshot, userConfirmed: Bool, taintState: TaintState?, pid: pid_t?) async throws -> (Bool, String) {
        switch action {
        case .openApp(let name):
            let context = ToolExecutionContext(
                userConfirmed: userConfirmed,
                providerIsLocal: true,
                taintState: taintState,
                freshConfirmationArgs: userConfirmed ? ["app": name] : nil,
                freshConfirmationToolName: userConfirmed ? "open_app" : nil
            )
            let result = try await policyEngine.execute(tool: AppTool(), args: ["app": name], context: context)
            return (result.success, result.message)

        case .openURL(let raw):
            guard let url = URL(string: raw) else {
                throw ComputerUseError.invalidArgument("'\(raw)' is not a URL")
            }
            let scheme = url.scheme?.lowercased() ?? ""
            let effectiveTaint = taintState ?? TaintTracker.shared.currentState
            let trust: TrustLevel = effectiveTaint.isTainted ? .untrusted : .trusted
            guard scheme == "http" || scheme == "https" else {
                await AuditLogger.shared.log(
                    tool: "computer_use_open_url",
                    args: ["url": raw],
                    tier: .t4ExternalSideEffects,
                    trustState: trust,
                    success: false,
                    outcome: "denied"
                )
                return (false, "Blocked URL scheme '\(scheme)': only http and https URLs are allowed.")
            }
            if effectiveTaint.isTainted && !userConfirmed {
                await AuditLogger.shared.log(
                    tool: "computer_use_open_url",
                    args: ["url": raw],
                    tier: .t4ExternalSideEffects,
                    trustState: trust,
                    success: false,
                    outcome: "confirmation_required"
                )
                return (false, "Opening URLs requires confirmation while context is tainted by untrusted content.")
            }
            let opened = NSWorkspace.shared.open(url)
            await AuditLogger.shared.log(
                tool: "computer_use_open_url",
                args: ["url": raw],
                tier: .t1Reversible,
                trustState: trust,
                success: opened,
                outcome: opened ? "success" : "failure"
            )
            return (opened, opened ? "Opened \(url.absoluteString)." : "Could not open \(url.absoluteString).")

        case .openFile(let path):
            let effectiveTaint = taintState ?? TaintTracker.shared.currentState
            let trust: TrustLevel = effectiveTaint.isTainted ? .untrusted : .trusted
            do {
                let canonical = try fileValidator.validateApprovedPath(path, requireExisting: true)
                let opened = NSWorkspace.shared.open(URL(fileURLWithPath: canonical))
                await AuditLogger.shared.log(
                    tool: "computer_use_open_file",
                    args: ["path": canonical],
                    tier: .t1Reversible,
                    trustState: trust,
                    success: opened,
                    outcome: opened ? "success" : "failure"
                )
                return (opened, opened ? "Opened \(canonical)." : "Could not open \(canonical).")
            } catch {
                await AuditLogger.shared.log(
                    tool: "computer_use_open_file",
                    args: ["path": path],
                    tier: .t1Reversible,
                    trustState: trust,
                    success: false,
                    outcome: "denied"
                )
                return (false, "Cannot open '\(path)': \(error.localizedDescription)")
            }

        case .press(let id):
            let (element, target) = try resolve(id, in: snapshot)
            guard element.isEnabled else { return (false, "'\(element.label)' is disabled.") }
            switch target.kind {
            case .accessibility(let node):
                for name in ["AXPress", "AXPick", "AXConfirm"] where AXTreeWalker.actions(node).contains(name) {
                    if AXUIElementPerformAction(node, name as CFString) == .success {
                        return (true, "Pressed '\(element.label)'.")
                    }
                }
                return (false, "'\(element.label)' did not respond to press.")
            case .ocr(let rect):
                try verifyWindow(snapshot, pid: try requirePID(pid), staleID: id)
                try click(at: CGPoint(x: rect.midX, y: rect.midY))
                return (true, "Clicked '\(element.label)' on screen.")
            }

        case .setText(let id, let text):
            let (element, target) = try resolve(id, in: snapshot)
            if element.isSecure { throw ComputerUseError.forbidden("Pearl never types into secure fields.") }
            let targetPID = try requirePID(pid)
            switch target.kind {
            case .accessibility(let node):
                if AXTreeWalker.string(node, "AXSubrole") == "AXSecureTextField" {
                    throw ComputerUseError.forbidden("Pearl never types into secure fields.")
                }
                _ = AXUIElementSetAttributeValue(node, "AXFocused" as CFString, kCFBooleanTrue)
                if AXUIElementSetAttributeValue(node, "AXValue" as CFString, text as CFString) == .success {
                    return (true, "Set text in '\(element.label)'.")
                }
                // Some controls refuse AXValue. Before select-all and typing, confirm the focus is on this element.
                try requireFocus(pid: targetPID, target: node, clickPoint: nil, staleID: id)
                try await replaceFocusedText(with: text, pid: targetPID)
                return (true, "Typed text into '\(element.label)'.")
            case .ocr(let rect):
                try verifyWindow(snapshot, pid: targetPID, staleID: id)
                let point = CGPoint(x: rect.midX, y: rect.midY)
                try click(at: point)
                try await Task.sleep(nanoseconds: 80_000_000)
                try requireFocus(pid: targetPID, target: nil, clickPoint: point, staleID: id)
                try await replaceFocusedText(with: text, pid: targetPID)
                return (true, "Typed text into '\(element.label)'.")
            }

        case .selectMenu(let path):
            return try await selectMenu(path, pid: try requirePID(pid))

        case .keyShortcut(let raw):
            guard let chord = KeyShortcutParser.parse(raw) else {
                throw ComputerUseError.invalidArgument("Unknown key shortcut '\(raw)'")
            }
            postKey(chord, pid: pid)
            return (true, "Pressed \(raw).")

        case .scroll(let id, let direction):
            return try scroll(elementID: id, direction: direction, in: snapshot)

        case .runSkill(let name, let arguments):
            guard let runner = skillRunner else { throw ComputerUseError.noSkillRunner }
            // Confirm-risk skills run only when `execute` was given the runner's approval above.
            let output = try await runner.run(name: name, arguments: arguments, userConfirmed: userConfirmed)
            return (true, output)

        case .runTool(let name, let arguments):
            guard let tool = CentralToolCatalog.shared.tool(named: name) ?? ToolRegistry.shared.tool(named: name) else {
                return (false, "Unknown tool '\(name)'.")
            }
            let context = ToolExecutionContext(
                userConfirmed: userConfirmed,
                providerIsLocal: true,
                taintState: taintState,
                freshConfirmationArgs: userConfirmed ? arguments : nil,
                freshConfirmationToolName: userConfirmed ? name : nil
            )
            let result = try await policyEngine.execute(tool: tool, args: arguments, context: context)
            return (result.success, result.message)

        case .wait(let seconds):
            let clamped = min(max(seconds, 0), 10)
            try await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
            return (true, "Waited \(clamped) s.")

        case .ask(let question):
            return (true, question)

        case .done(let summary):
            return (true, summary)

        case .fail(let reason):
            return (false, reason)
        }
    }

    private func requirePID(_ pid: pid_t?) throws -> pid_t {
        guard let pid else { throw ComputerUseError.snapshotUnavailable("No live target application.") }
        return pid
    }

    // MARK: - Element resolution

    /// Resolves an id in this snapshot and re-reads the live element. Mismatch means the screen changed.
    private func resolve(_ id: Int, in snapshot: ScreenSnapshot) throws -> (UIElementRef, ElementTarget) {
        guard let element = snapshot.elements.first(where: { $0.id == id }) else {
            throw ComputerUseError.unknownElement(id)
        }
        guard let target = SnapshotRegistry.shared.target(for: snapshot, id: id), target.label == element.label else {
            throw ComputerUseError.staleSnapshot(id)
        }
        if case .accessibility(let node) = target.kind {
            guard Self.liveMatches(target: target, live: live.state(of: node)) else {
                throw ComputerUseError.staleSnapshot(id)
            }
        }
        return (element, target)
    }

    private func requireFocus(pid: pid_t, target: AXUIElement?, clickPoint: CGPoint?, staleID: Int) throws {
        let focused = live.focusedElement(pid: pid)
        if let violation = Self.fallbackFocusViolation(focused: focused, target: target, clickPoint: clickPoint, staleID: staleID) {
            throw violation
        }
    }

    // MARK: - Menus

    private func selectMenu(_ path: [String], pid: pid_t) async throws -> (Bool, String) {
        guard !path.isEmpty else { throw ComputerUseError.invalidArgument("Menu path is empty") }
        let app = AXUIElementCreateApplication(pid)
        guard let menuBar = AXTreeWalker.element(app, "AXMenuBar") else {
            return (false, "The frontmost app has no menu bar.")
        }

        let wanted = path.map(Self.normalizeTitle)
        var current = AXTreeWalker.children(menuBar, "AXChildren")
        for (index, component) in wanted.enumerated() {
            guard let item = current.first(where: { Self.normalizeTitle(AXTreeWalker.string($0, "AXTitle") ?? "") == component }) else {
                return (false, "Menu item not found: \(path.joined(separator: " > "))")
            }
            if index == wanted.count - 1 {
                let ok = AXUIElementPerformAction(item, "AXPress" as CFString) == .success
                return (ok, ok ? "Selected \(path.joined(separator: " > "))." : "Could not select \(path.joined(separator: " > ")).")
            }
            // Opening an intermediate menu reveals its submenu.
            _ = AXUIElementPerformAction(item, "AXPress" as CFString)
            try await Task.sleep(nanoseconds: 80_000_000)
            guard let submenu = AXTreeWalker.children(item, "AXChildren").first(where: { AXTreeWalker.string($0, "AXRole") == "AXMenu" }) else {
                return (false, "Menu item not found: \(path.joined(separator: " > "))")
            }
            current = AXTreeWalker.children(submenu, "AXChildren")
        }
        return (false, "Menu path was empty.")
    }

    static func normalizeTitle(_ raw: String) -> String {
        var text = LabelFolding.fold(raw)
        text = text.replacingOccurrences(of: "\u{2026}", with: "...")
        while text.hasSuffix(".") { text.removeLast() }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Scrolling

    private func scroll(elementID: Int?, direction: AgentAction.ScrollDirection, in snapshot: ScreenSnapshot) throws -> (Bool, String) {
        var point = Self.mainDisplayCenter()
        if let elementID {
            let (element, target) = try resolve(elementID, in: snapshot)
            if case .accessibility(let node) = target.kind, let bar = AXTreeWalker.element(node, "AXVerticalScrollBar") {
                let action = direction == .down ? "AXIncrement" : "AXDecrement"
                var moved = true
                for _ in 0..<5 {
                    if AXUIElementPerformAction(bar, action as CFString) != .success {
                        moved = false
                        break
                    }
                }
                if moved { return (true, "Scrolled \(direction.rawValue).") }
            }
            if let frame = element.frame {
                point = CGPoint(x: frame.x + frame.width / 2, y: frame.y + frame.height / 2)
            }
        }
        try postWheel(at: point, lines: direction == .down ? -8 : 8)
        return (true, "Scrolled \(direction.rawValue).")
    }

    private static func mainDisplayCenter() -> CGPoint {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        return CGPoint(x: bounds.midX, y: bounds.midY)
    }

    // MARK: - Event synthesis

    private func click(at point: CGPoint) throws {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left),
              let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) else {
            throw ComputerUseError.eventFailed("could not create mouse event")
        }
        move.post(tap: .cghidEventTap)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private func postWheel(at point: CGPoint, lines: Int32) throws {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left),
              let wheel = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0) else {
            throw ComputerUseError.eventFailed("could not create scroll event")
        }
        move.post(tap: .cghidEventTap)
        wheel.post(tap: .cghidEventTap)
    }

    /// Keys go to the verified target pid when one is known, otherwise to the HID tap.
    private func postKey(_ chord: KeyChord, pid: pid_t?) {
        let source = CGEventSource(stateID: .hidSystemState)
        var flags = CGEventFlags()
        if chord.modifiers.contains(.command) { flags.insert(.maskCommand) }
        if chord.modifiers.contains(.shift) { flags.insert(.maskShift) }
        if chord.modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if chord.modifiers.contains(.control) { flags.insert(.maskControl) }
        if chord.modifiers.contains(.function) { flags.insert(.maskSecondaryFn) }

        for keyDown in [true, false] {
            if let event = CGEvent(keyboardEventSource: source, virtualKey: chord.keyCode, keyDown: keyDown) {
                event.flags = flags
                Self.deliver(event, pid: pid)
            }
        }
    }

    private static func deliver(_ event: CGEvent, pid: pid_t?) {
        if let pid {
            event.postToPid(pid)
        } else {
            event.post(tap: .cghidEventTap)
        }
    }

    /// Select all in the focused control, then type the replacement text. Callers verify focus first.
    private func replaceFocusedText(with text: String, pid: pid_t) async throws {
        postKey(KeyChord(keyCode: 0x00, modifiers: [.command]), pid: pid)
        try await Task.sleep(nanoseconds: 40_000_000)
        try await typeUnicode(text, pid: pid)
    }

    private func typeUnicode(_ text: String, pid: pid_t) async throws {
        let source = CGEventSource(stateID: .hidSystemState)
        let units = Array(text.utf16)
        var index = 0
        while index < units.count {
            let chunk = Array(units[index..<min(index + 20, units.count)])
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                throw ComputerUseError.eventFailed("could not create keyboard event")
            }
            down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            Self.deliver(down, pid: pid)
            Self.deliver(up, pid: pid)
            index += 20
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
