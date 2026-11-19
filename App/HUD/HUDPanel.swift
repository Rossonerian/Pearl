import AppKit

/// Floating HUD Panel managing window geometry, animations, and interactive surfaces.
///
/// The capsule sits flush under the notch on notched displays, or just below the menu bar elsewhere, on the screen
/// that holds the mouse cursor. The window size comes from `HUDView.desiredWindowSize`, which accounts for the stacked
/// input bar, response card, and history panel, plus the transparent glow insets. Expansion animates at 60 Hz.
public final class HUDPanel: NSPanel {
    public let hudView: HUDView

    // Auto-leave lifecycle
    private var autoLeaveWorkItem: DispatchWorkItem?
    private var appSwitchObserver: NSObjectProtocol?
    private var appearanceObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?
    private var lastAnnouncedText: String = ""

    // Follow-up window (Siri-style): stays open after an answer, extended by key presses and hover.
    private var followUpActive = false
    private var followUpSeconds: TimeInterval = 8
    private var lastFollowUpExtendAt: TimeInterval = 0

    // Click-through: the transparent glow inset is ignored by the mouse unless the cursor is over an interactive surface.
    private var mouseMovedLocalMonitor: Any?
    private var mouseMovedGlobalMonitor: Any?
    private var lastClickThroughUpdateAt: TimeInterval = 0
    private var clickThroughWork: DispatchWorkItem?
    private static let clickThroughMinInterval: TimeInterval = 1.0 / 30.0

    public var onTextInputOpened: (() -> Void)?
    /// Escape on the HUD. AppDelegate decides whether it stops an agent run or cancels the current turn.
    /// When nil, Escape simply hides the HUD.
    public var onEscapePressed: (() -> Void)?
    /// Called whenever the HUD hides, so the app can stop listening and speech.
    public var onHide: (() -> Void)?

    /// When false (default), live speech partials are not shown in the capsule; it reads "Listening...".
    public var showUserTranscript: Bool {
        get { hudView.showUserTranscript }
        set { hudView.showUserTranscript = newValue }
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    /// The screen the HUD belongs on: the one under the mouse cursor, else the menu-bar screen.
    static func targetScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            return screen
        }
        return NSScreen.screens.first ?? NSScreen.main
    }

    /// Computes the window rect for the given window size, anchored according to `PearlAppearance.hudPosition`.
    /// `insets` are the transparent glow insets. The capsule's top edge sits flush under the notch (`frame.maxY`
    /// minus the top safe-area inset) on notched screens, and just below the menu bar on the others.
    /// The inset above the capsule is transparent and click-through.
    private static func anchoredRect(size: NSSize, insets: NSEdgeInsets) -> NSRect {
        guard let screen = targetScreen() else {
            return NSRect(origin: .zero, size: size)
        }
        let margin: CGFloat = 16.0
        let notchInset = screen.safeAreaInsets.top
        let capsuleTop: CGFloat = notchInset > 0
            ? screen.frame.maxY - notchInset
            : screen.visibleFrame.maxY - 6.0
        let topY = capsuleTop + insets.top - size.height
        let visible = screen.visibleFrame
        let x: CGFloat
        let y: CGFloat
        switch PearlAppearance.shared.hudPosition {
        case .notch:
            x = screen.frame.midX - size.width / 2.0
            y = topY
        case .topLeft:
            x = visible.minX + margin - insets.left
            y = topY
        case .topRight:
            x = visible.maxX - margin + insets.right - size.width
            y = topY
        case .bottomCenter:
            x = screen.frame.midX - size.width / 2.0
            y = visible.minY + margin - insets.bottom
        }
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    public init() {
        let view = HUDView(frame: .zero)
        let size = view.desiredWindowSize
        view.frame = NSRect(origin: .zero, size: size)
        view.autoresizingMask = [.width, .height]
        self.hudView = view

        let rect = Self.anchoredRect(size: size, insets: view.glowInsets)

        super.init(
            contentRect: rect,
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless],
            backing: .buffered,
            defer: false
        )

        // Glass legibility: the HUD is always drawn in dark appearance, so labels and the fallback fill agree.
        self.appearance = NSAppearance(named: .darkAqua)
        self.isOpaque = false
        self.backgroundColor = .clear
        self.level = .statusBar
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        self.hasShadow = true
        self.hidesOnDeactivate = false
        // Keyboard focus without activating Pearl: the panel becomes key, the user's app stays frontmost.
        self.becomesKeyOnlyIfNeeded = false
        self.contentView = hudView

        setupCallbacks()

        appearanceObserver = NotificationCenter.default.addObserver(
            forName: .pearlAppearanceChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncWindowFrameToState(animated: true)
            }
        }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncWindowFrameToState(animated: false)
            }
        }
    }

    private func setupCallbacks() {
        hudView.onDismissRequested = { [weak self] in
            guard let self else { return }
            if let onEscapePressed = self.onEscapePressed {
                onEscapePressed()
            } else {
                self.hidePill()
            }
        }

        hudView.onUserInteraction = { [weak self] in
            self?.extendFollowUpIfNeeded()
        }

        hudView.onResponseToggled = { [weak self] in
            self?.syncWindowFrameToState(animated: true)
        }

        hudView.onToggleHistoryRequested = { [weak self] in
            guard let self = self else { return }
            if self.hudView.isHistoryExpanded {
                self.cancelAutoLeave()
            }
            self.syncWindowFrameToState(animated: true)
        }

        hudView.onToggleTextInputRequested = { [weak self] in
            guard let self = self else { return }
            if self.hudView.isTextInputExpanded {
                self.cancelAutoLeave()
                self.onTextInputOpened?()
                self.syncWindowFrameToState(animated: true)
                self.focusCommandField()
            } else {
                self.syncWindowFrameToState(animated: true)
            }
        }

        hudView.onConfirmationResolved = { [weak self] in
            self?.syncWindowFrameToState(animated: true)
        }
    }

    /// Makes the panel key so typing lands in the command field. Pearl is not activated, so the user's app keeps focus.
    private func focusCommandField() {
        makeKeyAndOrderFront(nil)
        makeFirstResponder(hudView.commandTextField)
        announceVoiceOver("Command input expanded")
    }

    // MARK: - Frame Synchronization

    public func syncWindowFrameToState(animated: Bool = true) {
        let size = hudView.desiredWindowSize
        let targetRect = Self.anchoredRect(size: size, insets: hudView.glowInsets)
        let viewFrame = NSRect(origin: .zero, size: size)

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !animated || reduceMotion {
            setFrame(targetRect, display: true, animate: false)
            hudView.frame = viewFrame
            hudView.layout()
        } else {
            NSAnimationContext.runAnimationGroup { context in
                // Duration follows PearlAppearance.animationSpeed (0.12 / 0.18 / 0.28 s)
                context.duration = PearlAppearance.shared.animationDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                self.animator().setFrame(targetRect, display: true)
                self.hudView.animator().frame = viewFrame
            } completionHandler: { [weak self] in
                self?.hudView.layout()
                self?.refreshClickThrough()
            }
        }
        refreshClickThrough()
    }

    // MARK: - Click-Through Outside Interactive Surfaces

    /// Window-coordinate rects of everything the user can interact with: the capsule (which hosts the
    /// confirmation banner) plus any visible input bar, response card, or history panel.
    private func interactiveWindowRects() -> [NSRect] {
        var surfaces: [NSView] = [hudView.capsuleSurface]
        if !hudView.inputSurface.isHidden { surfaces.append(hudView.inputSurface) }
        if !hudView.responseSurface.isHidden { surfaces.append(hudView.responseSurface) }
        if !hudView.historySurface.isHidden { surfaces.append(hudView.historySurface) }
        if !hudView.agentPlanHost.isHidden { surfaces.append(hudView.agentPlanHost) }
        return surfaces.map { $0.convert($0.bounds, to: nil) }
    }

    /// Sets `ignoresMouseEvents` from the cursor position: false over an interactive surface, true elsewhere.
    private func updateClickThrough() {
        guard isVisible else {
            ignoresMouseEvents = true
            return
        }
        let mouse = NSEvent.mouseLocation
        let origin = frame.origin
        let overInteractive = interactiveWindowRects().contains { rect in
            rect.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -1, dy: -1).contains(mouse)
        }
        ignoresMouseEvents = !overInteractive
        if overInteractive {
            extendFollowUpIfNeeded()
        }
    }

    /// Re-evaluates click-through at most 30 times per second. A trailing update runs so the last position counts.
    private func throttledClickThroughUpdate() {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastClickThroughUpdateAt
        if elapsed >= Self.clickThroughMinInterval {
            lastClickThroughUpdateAt = now
            updateClickThrough()
        } else if clickThroughWork == nil {
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.clickThroughWork = nil
                    self.lastClickThroughUpdateAt = ProcessInfo.processInfo.systemUptime
                    self.updateClickThrough()
                }
            }
            clickThroughWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (Self.clickThroughMinInterval - elapsed), execute: work)
        }
    }

    /// Starts tracking the pointer while visible and re-evaluates click-through. Stops tracking when hidden.
    private func refreshClickThrough() {
        guard isVisible else {
            stopPointerTracking()
            return
        }
        startPointerTracking()
        updateClickThrough()
    }

    private func startPointerTracking() {
        guard mouseMovedLocalMonitor == nil, mouseMovedGlobalMonitor == nil else { return }
        mouseMovedLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            MainActor.assumeIsolated {
                self?.throttledClickThroughUpdate()
            }
            return event
        }
        mouseMovedGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.throttledClickThroughUpdate()
            }
        }
    }

    private func stopPointerTracking() {
        if let monitor = mouseMovedLocalMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMovedLocalMonitor = nil
        }
        if let monitor = mouseMovedGlobalMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMovedGlobalMonitor = nil
        }
        clickThroughWork?.cancel()
        clickThroughWork = nil
        ignoresMouseEvents = true
    }

    // MARK: - Presentation Controls

    /// Shows the answer while it streams in. Keeps the voice phase at speaking, re-sizes without animation
    /// (called up to ~20 Hz) and does not re-announce each update.
    public func showStreamingResponse(_ text: String) {
        guard !hudView.isConfirmationActive else { return }
        cancelAutoLeave()
        hudView.presentStatus(text, phase: .speaking)
        syncWindowFrameToState(animated: false)
        if !isVisible {
            orderFront(nil)
        }
        refreshClickThrough()
        CATransaction.flush()
    }

    /// Shows a status line or response. The voice phase is inferred from the text ("Listening..." listens,
    /// "Thinking..." with `thinking: true` thinks, idle lines stay idle, anything else is a spoken response).
    /// Any pending auto-leave is cancelled first, so a stale timer cannot hide a newer status.
    public func showPill(text: String = "Pearl standing by", thinking: Bool = false, tierBadge: String? = nil, isLocal: Bool = true) {
        cancelAutoLeave()
        if hudView.isConfirmationActive {
            hudView.dismissToolConfirmation()
        }
        hudView.setTierBadge(tierBadge ?? "", isLocal: isLocal)
        let phase: VoicePhase = thinking ? .thinking : VoicePhase.inferred(from: text)
        hudView.presentStatus(text, phase: phase)
        syncWindowFrameToState(animated: false)
        orderFront(nil)
        refreshClickThrough()
        CATransaction.flush()
        announceVoiceOver(text)
    }

    public func hidePill() {
        cancelAutoLeave()
        hudView.stopAnimation()
        hudView.setTextInputExpanded(false)
        hudView.setHistoryExpanded(false)
        hudView.dismissToolConfirmation()
        syncWindowFrameToState(animated: false)
        orderOut(nil)
        stopPointerTracking()
        CATransaction.flush()
        lastAnnouncedText = ""
        onHide?()
    }

    // MARK: - Agent Plan Card

    /// True while the live plan card is shown below the capsule.
    public var isAgentPlanCardShown: Bool { hudView.isAgentPlanShown }

    /// Shows the plan card below the capsule. Does nothing while a confirmation banner is on screen.
    public func showAgentPlanCard() {
        guard !hudView.isConfirmationActive else { return }
        cancelAutoLeave()
        hudView.setAgentPlanShown(true)
        syncWindowFrameToState(animated: true)
        orderFront(nil)
        refreshClickThrough()
        CATransaction.flush()
    }

    /// Hides the plan card and leaves the capsule for the caller to set (for example a collapsed "working" pill).
    public func hideAgentPlanCard() {
        hudView.setAgentPlanShown(false)
        syncWindowFrameToState(animated: true)
        refreshClickThrough()
    }

    /// Re-measures the plan card after its step list or message changed.
    public func refreshAgentPlanCard() {
        guard hudView.isAgentPlanShown else { return }
        syncWindowFrameToState(animated: false)
    }

    // MARK: - Voice Visuals

    /// Sets the voice phase (`idle`, `listening`, `thinking`, `speaking`). Safe to call from any thread.
    nonisolated public func setVoicePhase(_ phase: VoicePhase) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hudView.setVoicePhase(phase)
                self.syncWindowFrameToState(animated: true)
            }
        }
    }

    /// Feeds an activity level (0...1) to the voice visuals. Smoothed internally. Safe to call from any thread.
    nonisolated public func setVoiceLevel(_ level: Double) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.hudView.updateAudioLevel(CGFloat(level))
            }
        }
    }

    public func setTextInputExpanded(_ expanded: Bool) {
        hudView.setTextInputExpanded(expanded)
        if expanded {
            cancelAutoLeave()
            onTextInputOpened?()
        }
        syncWindowFrameToState(animated: true)
        if expanded {
            focusCommandField()
        }
    }

    public func toggleTextInput() {
        setTextInputExpanded(!hudView.isTextInputExpanded)
    }

    // MARK: - Auto-Leave Lifecycle

    /// Schedules automatic departure / dismissal of the HUD capsule after specified duration and/or app switch.
    public func scheduleAutoLeave(after seconds: TimeInterval, dismissOnAppSwitch: Bool) {
        cancelAutoLeave()

        if dismissOnAppSwitch {
            appSwitchObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self = self else { return }
                if !self.hudView.isConfirmationActive && !self.hudView.isTextInputExpanded {
                    self.hidePill()
                }
            }
        }

        if seconds > 0 {
            armAutoLeaveWorkItem(after: seconds)
        }
    }

    /// Replaces the pending auto-leave timer. Does not touch the app-switch observer or the follow-up state.
    private func armAutoLeaveWorkItem(after seconds: TimeInterval) {
        autoLeaveWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if !self.hudView.isConfirmationActive && !self.hudView.isHistoryExpanded && !self.hudView.isTextInputExpanded {
                self.hidePill()
            }
        }
        autoLeaveWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: workItem)
    }

    /// Cancels any scheduled auto-leave work item, unregisters the application activation observer and ends
    /// the follow-up window.
    public func cancelAutoLeave() {
        autoLeaveWorkItem?.cancel()
        autoLeaveWorkItem = nil

        if let observer = appSwitchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            appSwitchObserver = nil
        }

        if followUpActive {
            followUpActive = false
            hudView.setFollowUpHint(false)
        }
    }

    // MARK: - Follow-up Window

    /// True while the HUD waits after an answer for a follow-up (typed or spoken).
    public var isFollowUpActive: Bool { followUpActive }

    /// After an answer finishes, keeps the HUD open in the "Follow up…" state for `seconds`. Key presses and
    /// hovering over the HUD extend the window; Escape closes it. The session keeps running.
    public func beginFollowUpWindow(seconds: TimeInterval = 8) {
        guard !hudView.isConfirmationActive else { return }
        scheduleAutoLeave(after: seconds, dismissOnAppSwitch: true)
        followUpSeconds = seconds
        followUpActive = true
        lastFollowUpExtendAt = ProcessInfo.processInfo.systemUptime
        hudView.setFollowUpHint(true)
    }

    /// Re-arms the follow-up timer on user activity. Throttled to twice per second.
    private func extendFollowUpIfNeeded() {
        guard followUpActive, isVisible else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastFollowUpExtendAt >= 0.5 else { return }
        lastFollowUpExtendAt = now
        armAutoLeaveWorkItem(after: followUpSeconds)
    }

    deinit {
        cancelAutoLeave()
        clickThroughWork?.cancel()
        if let observer = appearanceObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let monitor = mouseMovedLocalMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = mouseMovedGlobalMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    // MARK: - Interactive Tool Confirmation

    /// Presents an interactive prompt inside the HUD capsule for tool proposals requiring confirmation.
    /// Return and Escape cancel; Cmd+Return (or a click on Confirm) confirms.
    public func showConfirmation(
        toolName: String,
        prompt: String,
        tier: String = "T2",
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        cancelAutoLeave()
        hudView.presentToolConfirmation(
            toolName: toolName,
            prompt: prompt,
            tier: tier,
            onConfirm: onConfirm,
            onCancel: onCancel
        )
        syncWindowFrameToState(animated: true)
        orderFront(nil)
        makeKey()
        refreshClickThrough()
        CATransaction.flush()
        announceVoiceOver("Confirmation required for \(toolName): \(prompt)")
    }

    /// True while a tool confirmation banner is on screen and awaiting Confirm or Cancel.
    public var hasPendingConfirmation: Bool { hudView.isConfirmationActive }

    public func dismissConfirmation() {
        hudView.dismissToolConfirmation()
        syncWindowFrameToState(animated: true)
    }

    // MARK: - Conversation History

    public func toggleHistory() {
        hudView.toggleHistory()
        if hudView.isHistoryExpanded {
            cancelAutoLeave()
        }
        syncWindowFrameToState(animated: true)
    }

    public func setHistoryExpanded(_ expanded: Bool) {
        hudView.setHistoryExpanded(expanded)
        if expanded {
            cancelAutoLeave()
        }
        syncWindowFrameToState(animated: true)
    }

    /// Records a finished conversation turn. One-off device commands (volume, timers, battery, time) are not kept.
    public func recordTurn(
        userUtterance: String,
        assistantResponse: String,
        badgeLabel: String? = nil,
        isLocal: Bool = true,
        latencyMs: Double? = nil
    ) {
        guard !HUDHistoryPolicy.isOneOff(userUtterance) else { return }
        let lower = (badgeLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanedBadge: String? = (isLocal || lower.isEmpty || lower == "on device" || lower == "ready" || lower == "t1 local") ? nil : badgeLabel
        let record = HUDTurnRecord(
            userText: userUtterance,
            assistantText: assistantResponse,
            badgeLabel: cleanedBadge,
            isLocal: isLocal,
            latencyMs: latencyMs
        )
        hudView.addTurnRecord(record)
    }

    public var isPillVisible: Bool {
        return isVisible
    }

    // MARK: - VoiceOver Support

    private func announceVoiceOver(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != lastAnnouncedText else { return }
        lastAnnouncedText = trimmed
        NSAccessibility.post(
            element: hudView,
            notification: .announcementRequested,
            userInfo: [
                .announcement: trimmed,
                .priority: NSAccessibilityPriorityLevel.high.rawValue
            ]
        )
    }
}
