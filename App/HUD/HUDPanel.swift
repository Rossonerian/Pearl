import AppKit

/// Floating HUD Panel managing window geometry, animations, and interactive surfaces.
///
/// Anchors directly below the physical notch / top screen edge (`screenMaxY - 6.0`).
/// The window size comes from `HUDView.desiredWindowSize`, which accounts for the stacked input bar,
/// response card, and history panel, plus the transparent glow insets. Expansion animates at 60 Hz.
public final class HUDPanel: NSPanel {
    public let hudView: HUDView

    // Auto-leave lifecycle
    private var autoLeaveWorkItem: DispatchWorkItem?
    private var appSwitchObserver: NSObjectProtocol?
    private var appearanceObserver: NSObjectProtocol?
    private var lastAnnouncedText: String = ""

    // Click-through: the transparent glow inset is ignored by the mouse unless the cursor is over an interactive surface.
    private var mouseMovedLocalMonitor: Any?
    private var mouseMovedGlobalMonitor: Any?

    public var onTextInputOpened: (() -> Void)?

    /// When false (default), live speech partials are not shown in the capsule; it reads "Listening...".
    public var showUserTranscript: Bool {
        get { hudView.showUserTranscript }
        set { hudView.showUserTranscript = newValue }
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    /// Computes the window rect for the given window size, anchored according to `PearlAppearance.hudPosition`.
    /// `insets` are the transparent glow insets. Top-anchored windows rise by the top inset so the capsule's
    /// top edge stays 6 pt below the screen top; the inset above it is transparent and click-through.
    private static func anchoredRect(size: NSSize, insets: NSEdgeInsets) -> NSRect {
        let screen = NSScreen.main?.visibleFrame ?? NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1470, height: 956)
        let margin: CGFloat = 16.0
        let topY = screen.maxY - 6.0 - size.height + insets.top
        let x: CGFloat
        let y: CGFloat
        switch PearlAppearance.shared.hudPosition {
        case .notch:
            x = screen.origin.x + (screen.width - size.width) / 2.0
            y = topY
        case .topLeft:
            x = screen.minX + margin - insets.left
            y = topY
        case .topRight:
            x = screen.maxX - margin + insets.right - size.width
            y = topY
        case .bottomCenter:
            x = screen.origin.x + (screen.width - size.width) / 2.0
            y = screen.minY + margin - insets.bottom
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

        self.isOpaque = false
        self.backgroundColor = .clear
        self.level = .statusBar
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        self.hasShadow = true
        self.hidesOnDeactivate = false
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
    }

    private func setupCallbacks() {
        hudView.onDismissRequested = { [weak self] in
            self?.hidePill()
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
                self.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                self.makeFirstResponder(self.hudView.commandTextField)
                self.announceVoiceOver("Command input expanded")
            } else {
                self.syncWindowFrameToState(animated: true)
            }
        }

        hudView.onConfirmationResolved = { [weak self] in
            self?.syncWindowFrameToState(animated: true)
        }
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
                self?.updateClickThrough()
            }
            return event
        }
        mouseMovedGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateClickThrough()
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
        ignoresMouseEvents = true
    }

    // MARK: - Presentation Controls

    /// Shows the answer while it streams in. Keeps the voice phase at speaking, re-sizes without animation
    /// (called up to ~20 Hz) and does not re-announce each update.
    public func showStreamingResponse(_ text: String) {
        guard !hudView.isConfirmationActive else { return }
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
    public func showPill(text: String = "Pearl standing by", thinking: Bool = false, tierBadge: String? = nil, isLocal: Bool = true) {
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
            makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            makeFirstResponder(hudView.commandTextField)
            announceVoiceOver("Command input expanded")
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
            let workItem = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                if !self.hudView.isConfirmationActive && !self.hudView.isHistoryExpanded && !self.hudView.isTextInputExpanded {
                    self.hidePill()
                }
            }
            self.autoLeaveWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: workItem)
        }
    }

    /// Cancels any scheduled auto-leave work item and unregisters the application activation observer.
    public func cancelAutoLeave() {
        autoLeaveWorkItem?.cancel()
        autoLeaveWorkItem = nil

        if let observer = appSwitchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            appSwitchObserver = nil
        }
    }

    deinit {
        cancelAutoLeave()
        if let observer = appearanceObserver {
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

    public func recordTurn(
        userUtterance: String,
        assistantResponse: String,
        badgeLabel: String? = nil,
        isLocal: Bool = true,
        latencyMs: Double? = nil
    ) {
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
