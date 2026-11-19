import AppKit
import SwiftUI

/// Flipped NSView container so history scroll content and stacked bars align cleanly from top to bottom.
public final class FlippedView: NSView {
    public override var isFlipped: Bool { true }
}

/// Custom borderless AppKit button with accessible exterior keyboard focus ring support.
public final class InstrumentButton: NSButton {
    public override var acceptsFirstResponder: Bool { true }

    public override func awakeFromNib() {
        super.awakeFromNib()
        focusRingType = .exterior
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusRingType = .exterior
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        focusRingType = .exterior
    }

    public override var focusRingMaskBounds: NSRect {
        return bounds
    }

    public override func drawFocusRingMask() {
        let radius = layer?.cornerRadius ?? 6.0
        let path = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        path.fill()
    }
}

/// Model representing a single user/assistant conversation turn.
public struct HUDTurnRecord: Identifiable, Sendable, Codable {
    public let id: UUID
    public let timestamp: Date
    public let userText: String
    public let assistantText: String
    public let badgeLabel: String?
    public let isLocal: Bool
    public let latencyMs: Double?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        userText: String,
        assistantText: String,
        badgeLabel: String? = nil,
        isLocal: Bool = true,
        latencyMs: Double? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.userText = userText
        self.assistantText = assistantText
        self.badgeLabel = badgeLabel
        self.isLocal = isLocal
        self.latencyMs = latencyMs
    }
}

/// Non-interactive decoration layer (opaque fallback fill, focus/high-contrast outline).
/// Never hit-tested, so it cannot swallow clicks meant for controls.
final class HUDDecorationView: NSView {
    public override var isFlipped: Bool { true }
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// One Liquid Glass surface.
///
/// Wraps an `NSGlassEffectView` whose `contentView` is `content`, the host for the surface's controls.
/// Under Reduce Transparency an opaque `windowBackgroundColor` fill is shown beneath the glass.
public final class HUDGlassSurface: NSView {
    public let glass = NSGlassEffectView()
    public let content = FlippedView()
    private let opaqueFallback = HUDDecorationView()
    private let outline = HUDDecorationView()
    /// Dark scrim behind the text. Shown only for the Clear glass style, where the background can be bright.
    private let scrim = HUDDecorationView()

    /// Opaque dark fill for Reduce Transparency. Fixed rather than semantic so it stays dark in every appearance.
    static let opaqueFallbackColor = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.13, alpha: 0.97)

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        opaqueFallback.wantsLayer = true
        opaqueFallback.layer?.backgroundColor = Self.opaqueFallbackColor.cgColor
        opaqueFallback.isHidden = true

        scrim.wantsLayer = true
        scrim.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
        scrim.isHidden = true

        outline.wantsLayer = true
        outline.layer?.borderWidth = 1.0
        outline.isHidden = true

        glass.contentView = content
        content.addSubview(scrim, positioned: .below, relativeTo: nil)
        addSubview(opaqueFallback)
        addSubview(glass)
        addSubview(outline)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let rect = NSRect(origin: .zero, size: newSize)
        opaqueFallback.frame = rect
        glass.frame = rect
        content.frame = rect
        scrim.frame = rect
        outline.frame = rect
    }

    public func setCornerRadius(_ radius: CGFloat) {
        glass.cornerRadius = radius
        opaqueFallback.layer?.cornerRadius = radius
        scrim.layer?.cornerRadius = radius
        outline.layer?.cornerRadius = radius
    }

    /// Applies glass material settings and the optional outline. Pass `outline: nil` to hide it.
    public func apply(
        style: NSGlassEffectView.Style,
        tint: NSColor?,
        reduceTransparency: Bool,
        outline outlineColor: NSColor?,
        outlineWidth: CGFloat = 1.0,
        scrim showScrim: Bool = false
    ) {
        glass.style = style
        glass.tintColor = tint
        opaqueFallback.isHidden = !reduceTransparency
        scrim.isHidden = !showScrim || reduceTransparency
        if let outlineColor {
            outline.isHidden = false
            outline.layer?.borderColor = outlineColor.cgColor
            outline.layer?.borderWidth = outlineWidth
        } else {
            outline.isHidden = true
        }
    }
}

/// Floating HUD View for Pearl.
///
/// Layout, top to bottom (bottom-center mode mirrors it upward):
/// 1. Capsule (`400x48` at `.regular` size): voice aura or indicator, status line, keyboard and history toggles.
///    While listening it shows only "Listening..." plus the aura. User speech is never rendered unless
///    `showUserTranscript` is enabled.
/// 2. Compact text command bar (`420x40`) for typed queries.
/// 3. Response card: a rounded glass card with wrapped response text. It grows to eight lines, then scrolls.
/// 4. Conversation history panel with SF Mono timestamps and tabular latency metrics.
///
/// The window carries transparent insets (`glowInsets`) so the voice aura can glow outside the capsule.
/// Clicks in the insets are not hit-tested.
public final class HUDView: NSView, NSTextFieldDelegate {

    public override var isFlipped: Bool { true }

    /// Current HUD size multiplier from `PearlAppearance.hudSize`. Applied to all layout constants.
    private var k: CGFloat { PearlAppearance.shared.hudScale }

    // MARK: - Glass container (groups sibling glass surfaces so they blend and morph)
    public let glassContainer = NSGlassEffectContainerView()
    private let glassLayer = FlippedView()

    // MARK: - Voice visuals (behind the glass so the aura shows through it)
    public let voiceState: VoiceVisualState
    public let voiceAuraView: NSHostingView<VoiceAuraRootView>

    // MARK: - Subviews: Top Capsule
    public let capsuleSurface = HUDGlassSurface()
    public let statusLabel = NSTextField(labelWithString: "Pearl standing by")
    public let badgeLabel = NSTextField(labelWithString: "")
    public let capsuleDivider = NSView()
    public let textInputToggleButton = InstrumentButton()
    public let historyToggleButton = InstrumentButton()

    // MARK: - Subviews: Interactive Tool Confirmation Banner (hosted inside the capsule)
    public let confirmationContainer = NSView()
    public let confirmationIcon = NSImageView()
    public let confirmationBadge = NSTextField(labelWithString: "T2 CONFIRM")
    public let confirmationToolLabel = NSTextField(labelWithString: "")
    public let confirmationPromptLabel = NSTextField(labelWithString: "")
    public let confirmButton = InstrumentButton()
    public let cancelButton = InstrumentButton()

    // MARK: - Subviews: Compact Text Command Bar (420x40)
    public let inputSurface = HUDGlassSurface()
    public let inputContentView = FlippedView()
    public let inputPromptIcon = NSImageView()
    public let commandTextField = NSTextField()
    public let commandSubmitButton = InstrumentButton()

    // MARK: - Subviews: Response card (wrapped, scrollable, below the capsule)
    public let responseSurface = HUDGlassSurface()
    public let responseScrollView = NSScrollView()
    public let responseDocumentView = FlippedView()
    public let responseLabel = NSTextField(wrappingLabelWithString: "")
    /// "Show more" / "Show less" for long answers. Hidden when the whole answer fits in the collapsed card.
    public let responseDisclosureButton = InstrumentButton()

    // MARK: - Subviews: Agent plan card (SwiftUI, below the capsule, shown during an agent run)
    public let agentPlanModel: AgentPlanModel
    public let agentPlanHost: NSHostingView<AgentPlanCardView>
    public private(set) var isAgentPlanShown = false

    // MARK: - Subviews: Expandable Conversation History Panel
    public let historySurface = HUDGlassSurface()
    public let historyHeaderLabel = NSTextField(labelWithString: "Recent Turns")
    public let historyCountBadge = NSTextField(labelWithString: "0 turns")
    public let historyCollapseButton = InstrumentButton()
    public let historyScrollView = NSScrollView()
    public let historyDocumentView = FlippedView()

    // MARK: - State
    public private(set) var isHistoryExpanded: Bool = false
    public private(set) var isTextInputExpanded: Bool = false
    public private(set) var isConfirmationActive: Bool = false
    public private(set) var turnRecords: [HUDTurnRecord] = []
    public private(set) var voicePhase: VoicePhase = .idle

    /// Text shown in the response card, or nil when no card is displayed.
    public private(set) var responseText: String?
    /// True while a long answer is shown at three lines; false when expanded to eight lines and scrolling.
    public private(set) var responseCollapsed = true
    /// Set when the history panel must be rebuilt (new turn, appearance change, history opened).
    private var historyNeedsRender = true
    /// Width the history cards were last built for.
    private var renderedHistoryWidth: CGFloat = -1
    /// Shown in the badge slot while the HUD waits for a follow-up.
    private static let followUpHintText = "Follow up…"

    /// When false (default), live speech partials are never displayed; the capsule reads "Listening...".
    public var showUserTranscript: Bool = false {
        didSet {
            if voicePhase == .listening { applyStatusLabel("Listening...") }
        }
    }

    private var isInputFocused: Bool = false
    private var pendingConfirmAction: (() -> Void)?
    private var pendingCancelAction: (() -> Void)?
    private var accessibilityObserver: NSObjectProtocol?
    private var appearanceObserver: NSObjectProtocol?

    // Callbacks
    public var onDismissRequested: (() -> Void)?
    public var onToggleHistoryRequested: (() -> Void)?
    public var onToggleTextInputRequested: (() -> Void)?
    public var onSubmitTextQuery: ((String) -> Void)?
    public var onConfirmationResolved: (() -> Void)?
    /// Key press or click inside the HUD. The panel uses it to extend the follow-up window.
    public var onUserInteraction: (() -> Void)?
    /// The response card was expanded or collapsed; the panel re-syncs the window size.
    public var onResponseToggled: (() -> Void)?

    /// Most recent turns kept in memory and in `history.json`.
    static let maxTurnRecords = 50

    // Date formatter for SF Mono timestamps
    private let timestampFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    public override init(frame frameRect: NSRect) {
        let state = VoiceVisualState()
        self.voiceState = state
        self.voiceAuraView = NSHostingView(rootView: VoiceAuraRootView(state: state))
        let planModel = AgentPlanModel()
        self.agentPlanModel = planModel
        self.agentPlanHost = NSHostingView(rootView: AgentPlanCardView(model: planModel))
        super.init(frame: frameRect)

        // Glass legibility: text colours are written for a dark background, so the HUD is pinned to dark.
        self.appearance = NSAppearance(named: .darkAqua)
        turnRecords = HUDHistoryStore.load()

        voiceAuraView.sizingOptions = []
        voiceAuraView.autoresizingMask = [.width, .height]
        // The orb is the only visual indicator of the phase, so VoiceOver reads it as a labelled image.
        voiceAuraView.setAccessibilityElement(true)
        voiceAuraView.setAccessibilityRole(.image)
        addSubview(voiceAuraView)

        glassContainer.contentView = glassLayer
        glassContainer.spacing = 6.0
        addSubview(glassContainer)
        glassLayer.addSubview(capsuleSurface)
        glassLayer.addSubview(inputSurface)
        glassLayer.addSubview(responseSurface)
        glassLayer.addSubview(historySurface)
        agentPlanHost.isHidden = true
        glassLayer.addSubview(agentPlanHost)

        setupTopCapsule()
        setupConfirmationBanner()
        setupTextInputBar()
        setupResponseCard()
        setupHistoryPanel()
        configureAccessibilityAndKeyChain()
        applyAppearance()

        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.applyAccessibilityAppearance()
            self?.updateLayoutFrames()
        }

        appearanceObserver = NotificationCenter.default.addObserver(
            forName: .pearlAppearanceChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyAppearance()
            }
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let observer = accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        if let observer = appearanceObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Typography

    /// Font scaled by `PearlAppearance.textScale`.
    private func hudFont(_ size: CGFloat, _ weight: NSFont.Weight = .regular, mono: Bool = false) -> NSFont {
        let scaled = size * PearlAppearance.shared.textFontFactor
        return mono
            ? NSFont.monospacedSystemFont(ofSize: scaled, weight: weight)
            : NSFont.systemFont(ofSize: scaled, weight: weight)
    }

    /// Single-line height for a font (ascent, descent, and leading).
    private static func lineHeight(for font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    /// Measures wrapped text height for a given frame width (no truncation, no line cap).
    private static func measuredHeight(_ text: String, font: NSFont, width: CGFloat) -> CGFloat {
        guard !text.isEmpty else { return ceil(lineHeight(for: font)) }
        let attributed = NSAttributedString(string: text, attributes: [.font: font])
        let rect = attributed.boundingRect(
            with: NSSize(width: max(20, width), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        return ceil(rect.height)
    }

    // MARK: - Setup Top Capsule

    private func setupTopCapsule() {
        // Status text
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.drawsBackground = false
        statusLabel.isBezeled = false
        statusLabel.isEditable = false
        capsuleSurface.content.addSubview(statusLabel)
        // Clicking the capsule text expands or collapses a long answer (compact-first).
        let statusClick = NSClickGestureRecognizer(target: self, action: #selector(handleStatusClicked))
        statusLabel.addGestureRecognizer(statusClick)

        // Cloud escalation indicator (never shown for local turns)
        badgeLabel.textColor = NSColor.systemTeal
        badgeLabel.drawsBackground = false
        badgeLabel.isBezeled = false
        badgeLabel.isEditable = false
        badgeLabel.alignment = .right
        badgeLabel.isHidden = true
        capsuleSurface.content.addSubview(badgeLabel)

        // Subtle vertical divider before utility buttons
        capsuleDivider.wantsLayer = true
        capsuleSurface.content.addSubview(capsuleDivider)

        // Compact keyboard input toggle button
        textInputToggleButton.bezelStyle = .regularSquare
        textInputToggleButton.isBordered = false
        textInputToggleButton.wantsLayer = true
        textInputToggleButton.layer?.cornerRadius = 6.0
        let kbConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        textInputToggleButton.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "Type Command")?.withSymbolConfiguration(kbConfig)
        textInputToggleButton.target = self
        textInputToggleButton.action = #selector(handleTextInputToggleClicked)
        textInputToggleButton.toolTip = "Type a command (⌘T or /)"
        capsuleSurface.content.addSubview(textInputToggleButton)

        // History toggle button
        historyToggleButton.bezelStyle = .regularSquare
        historyToggleButton.isBordered = false
        historyToggleButton.wantsLayer = true
        historyToggleButton.layer?.cornerRadius = 6.0
        let chevronConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        historyToggleButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "Toggle History")?.withSymbolConfiguration(chevronConfig)
        historyToggleButton.target = self
        historyToggleButton.action = #selector(handleHistoryToggleClicked)
        historyToggleButton.toolTip = "Toggle Conversation History (Tab)"
        capsuleSurface.content.addSubview(historyToggleButton)
    }

    @objc private func handleStatusClicked() {
        toggleResponseExpanded()
    }

    // MARK: - Setup Confirmation Banner

    private func setupConfirmationBanner() {
        confirmationContainer.wantsLayer = true
        confirmationContainer.isHidden = true
        capsuleSurface.content.addSubview(confirmationContainer)

        // Warning Icon
        let warnConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        confirmationIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Confirmation Required")?.withSymbolConfiguration(warnConfig)
        confirmationIcon.contentTintColor = NSColor.systemOrange
        confirmationContainer.addSubview(confirmationIcon)

        // Tier badge
        confirmationBadge.textColor = NSColor.systemOrange
        confirmationBadge.drawsBackground = false
        confirmationBadge.isBezeled = false
        confirmationBadge.isEditable = false
        confirmationContainer.addSubview(confirmationBadge)

        // Tool name header
        confirmationToolLabel.textColor = NSColor.white.withAlphaComponent(0.90)
        confirmationToolLabel.lineBreakMode = .byTruncatingTail
        confirmationToolLabel.drawsBackground = false
        confirmationToolLabel.isBezeled = false
        confirmationToolLabel.isEditable = false
        confirmationContainer.addSubview(confirmationToolLabel)

        // Prompt / destination detail label (full second row so target paths & destinations remain readable)
        confirmationPromptLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        confirmationPromptLabel.lineBreakMode = .byTruncatingMiddle
        confirmationPromptLabel.drawsBackground = false
        confirmationPromptLabel.isBezeled = false
        confirmationPromptLabel.isEditable = false
        confirmationContainer.addSubview(confirmationPromptLabel)

        // Confirm Button. Return cancels (the safe default); confirming takes Cmd+Return or a click.
        confirmButton.title = "Confirm ⌘↩"
        confirmButton.toolTip = "Confirm: click or Command+Return"
        confirmButton.wantsLayer = true
        confirmButton.isBordered = false
        confirmButton.layer?.cornerRadius = 7.0
        confirmButton.layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.22).cgColor
        confirmButton.layer?.borderWidth = 1.0
        confirmButton.layer?.borderColor = NSColor.systemGreen.withAlphaComponent(0.65).cgColor
        confirmButton.contentTintColor = NSColor.systemGreen
        confirmButton.target = self
        confirmButton.action = #selector(handleConfirmClicked)
        confirmationContainer.addSubview(confirmButton)

        // Cancel Button
        cancelButton.title = "Cancel ↩ / Esc"
        cancelButton.toolTip = "Cancel: Return or Escape"
        cancelButton.wantsLayer = true
        cancelButton.isBordered = false
        cancelButton.layer?.cornerRadius = 7.0
        cancelButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        cancelButton.layer?.borderWidth = 1.0
        cancelButton.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        cancelButton.contentTintColor = NSColor.white.withAlphaComponent(0.78)
        cancelButton.target = self
        cancelButton.action = #selector(handleCancelClicked)
        confirmationContainer.addSubview(cancelButton)
    }

    // MARK: - Setup Text Input Bar (420x40)

    private func setupTextInputBar() {
        inputSurface.isHidden = true

        inputSurface.content.addSubview(inputContentView)

        let promptConfig = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        inputPromptIcon.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?.withSymbolConfiguration(promptConfig)
        inputContentView.addSubview(inputPromptIcon)

        commandTextField.textColor = NSColor.white.withAlphaComponent(0.95)
        commandTextField.drawsBackground = false
        commandTextField.isBezeled = false
        commandTextField.isBordered = false
        commandTextField.isEditable = true
        commandTextField.isSelectable = true
        commandTextField.focusRingType = .none
        commandTextField.cell?.usesSingleLineMode = true
        commandTextField.cell?.isScrollable = true
        commandTextField.cell?.wraps = false
        commandTextField.placeholderString = "Type a command or ask Pearl…"
        commandTextField.delegate = self
        inputContentView.addSubview(commandTextField)

        commandSubmitButton.bezelStyle = .regularSquare
        commandSubmitButton.isBordered = false
        commandSubmitButton.wantsLayer = true
        commandSubmitButton.layer?.cornerRadius = 6.0
        let submitConfig = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        commandSubmitButton.image = NSImage(systemSymbolName: "arrow.up.circle.fill", accessibilityDescription: "Submit Command")?.withSymbolConfiguration(submitConfig)
        commandSubmitButton.contentTintColor = NSColor.white.withAlphaComponent(0.85)
        commandSubmitButton.target = self
        commandSubmitButton.action = #selector(handleSubmitClicked)
        commandSubmitButton.toolTip = "Execute Command (Return)"
        inputContentView.addSubview(commandSubmitButton)
    }

    // MARK: - Setup Response Card

    private func setupResponseCard() {
        responseSurface.isHidden = true

        responseScrollView.drawsBackground = false
        responseScrollView.hasVerticalScroller = true
        responseScrollView.hasHorizontalScroller = false
        responseScrollView.autohidesScrollers = true
        responseScrollView.borderType = .noBorder
        responseScrollView.documentView = responseDocumentView
        responseSurface.content.addSubview(responseScrollView)

        responseLabel.lineBreakMode = .byWordWrapping
        responseLabel.maximumNumberOfLines = 0
        responseLabel.drawsBackground = false
        responseLabel.isBezeled = false
        responseLabel.isBordered = false
        responseLabel.isEditable = false
        responseLabel.isSelectable = false
        responseLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        responseDocumentView.addSubview(responseLabel)

        responseDisclosureButton.bezelStyle = .regularSquare
        responseDisclosureButton.isBordered = false
        responseDisclosureButton.isHidden = true
        responseDisclosureButton.imagePosition = .imageTrailing
        responseDisclosureButton.target = self
        responseDisclosureButton.action = #selector(handleResponseDisclosureClicked)
        responseDisclosureButton.toolTip = "Show the full answer (Cmd+Down)"
        responseSurface.content.addSubview(responseDisclosureButton)
    }

    @objc private func handleResponseDisclosureClicked() {
        toggleResponseExpanded()
    }

    /// Expands or collapses a long answer in the response card. Also bound to Cmd+Down and a click on the capsule text.
    public func toggleResponseExpanded() {
        guard responseText != nil else { return }
        responseCollapsed.toggle()
        onUserInteraction?()
        updateDisclosureButton()
        onResponseToggled?()
        updateLayoutFrames()
    }

    private func updateDisclosureButton() {
        let chevron = responseCollapsed ? "chevron.down" : "chevron.up"
        let title = responseCollapsed ? "Show more" : "Show less"
        responseDisclosureButton.title = title
        responseDisclosureButton.font = hudFont(10.5, .medium)
        responseDisclosureButton.contentTintColor = NSColor.systemTeal
        responseDisclosureButton.image = NSImage(systemSymbolName: chevron, accessibilityDescription: title)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold))
        responseDisclosureButton.setAccessibilityLabel(responseCollapsed ? "Expand response" : "Collapse response")
    }

    // MARK: - Setup History Panel

    private func setupHistoryPanel() {
        historySurface.isHidden = true

        // Header
        historyHeaderLabel.textColor = NSColor.white.withAlphaComponent(0.85)
        historyHeaderLabel.drawsBackground = false
        historyHeaderLabel.isBezeled = false
        historyHeaderLabel.isEditable = false
        historySurface.content.addSubview(historyHeaderLabel)

        historyCountBadge.textColor = NSColor.white.withAlphaComponent(0.40)
        historyCountBadge.drawsBackground = false
        historyCountBadge.isBezeled = false
        historyCountBadge.isEditable = false
        historySurface.content.addSubview(historyCountBadge)

        historyCollapseButton.bezelStyle = .regularSquare
        historyCollapseButton.isBordered = false
        historyCollapseButton.wantsLayer = true
        historyCollapseButton.layer?.cornerRadius = 5.0
        historyCollapseButton.image = NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "Collapse History")
        historyCollapseButton.contentTintColor = NSColor.white.withAlphaComponent(0.50)
        historyCollapseButton.target = self
        historyCollapseButton.action = #selector(handleHistoryToggleClicked)
        historySurface.content.addSubview(historyCollapseButton)

        // Scroll view
        historyScrollView.drawsBackground = false
        historyScrollView.hasVerticalScroller = true
        historyScrollView.hasHorizontalScroller = false
        historyScrollView.autohidesScrollers = true
        historyScrollView.borderType = .noBorder
        historyScrollView.documentView = historyDocumentView
        historySurface.content.addSubview(historyScrollView)
    }

    // MARK: - Accessibility & Key View Chain

    private func configureAccessibilityAndKeyChain() {
        statusLabel.setAccessibilityLabel("Assistant status")
        badgeLabel.setAccessibilityLabel("Model escalation indicator")
        textInputToggleButton.setAccessibilityLabel("Type command")
        historyToggleButton.setAccessibilityLabel("Toggle conversation history")

        confirmationBadge.setAccessibilityLabel("Confirmation tier")
        confirmationToolLabel.setAccessibilityLabel("Pending tool")
        confirmationPromptLabel.setAccessibilityLabel("Pending action and destination")
        confirmButton.setAccessibilityLabel("Confirm pending action")
        cancelButton.setAccessibilityLabel("Cancel pending action")

        responseLabel.setAccessibilityLabel("Pearl response")
        commandTextField.setAccessibilityLabel("Command input")
        commandSubmitButton.setAccessibilityLabel("Submit command")
        historyCollapseButton.setAccessibilityLabel("Collapse conversation history")

        commandTextField.nextKeyView = commandSubmitButton
        commandSubmitButton.nextKeyView = textInputToggleButton
        textInputToggleButton.nextKeyView = historyToggleButton
        historyToggleButton.nextKeyView = commandTextField

        cancelButton.nextKeyView = confirmButton
        confirmButton.nextKeyView = cancelButton
    }

    /// Re-applies every theme-driven setting (fonts, glass material, accent, voice style) and re-lays out.
    /// Called on init and whenever `PearlAppearance` posts `.pearlAppearanceChanged`.
    private func applyAppearance() {
        statusLabel.font = hudFont(13.5, .medium)
        badgeLabel.font = hudFont(10, .medium, mono: true)
        confirmationBadge.font = hudFont(10, .semibold, mono: true)
        confirmationToolLabel.font = hudFont(11, .semibold)
        confirmationPromptLabel.font = hudFont(12, .medium)
        confirmButton.font = hudFont(11, .semibold)
        cancelButton.font = hudFont(11, .regular)
        commandTextField.font = hudFont(13)
        commandTextField.placeholderAttributedString = NSAttributedString(
            string: "Type a command or ask Pearl…",
            attributes: [
                .foregroundColor: NSColor.white.withAlphaComponent(0.42),
                .font: hudFont(13)
            ]
        )
        responseLabel.font = hudFont(13)
        historyHeaderLabel.font = hudFont(12, .semibold)
        historyCountBadge.font = hudFont(10, mono: true)

        // Voice visuals follow the accent and the chosen style.
        voiceState.style = PearlAppearance.shared.voiceVisualStyle
        voiceState.palette = VoicePalette.colors(for: PearlAppearance.shared.accentColor)

        // Liquid Glass sits on the surfaces that host interactive controls
        if #available(macOS 27.0, *) {
            capsuleSurface.glass.effectIsInteractive = true
            inputSurface.glass.effectIsInteractive = true
            responseSurface.glass.effectIsInteractive = true
        }

        historyNeedsRender = true
        updateHistoryCountBadge()
        updateDisclosureButton()
        applyAccessibilityAppearance()
        updateLayoutFrames()
    }

    private func applyAccessibilityAppearance() {
        let isHighContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let appearance = PearlAppearance.shared
        let accent = appearance.accentColor

        let glassStyle: NSGlassEffectView.Style = appearance.glassStyle == .clear ? .clear : .regular
        let tint = appearance.glassTintColor
        let hcOutline = NSColor.white.withAlphaComponent(0.45)

        // Glass draws its own surface; a hairline outline is only drawn for High Contrast.
        // Clear glass lets bright wallpaper through, so the text surfaces get a dark scrim behind the words.
        let scrim = appearance.glassStyle == .clear
        capsuleSurface.apply(
            style: glassStyle,
            tint: tint,
            reduceTransparency: reduceTransparency,
            outline: isHighContrast ? hcOutline : nil,
            scrim: scrim
        )

        // Focus state uses the accent color so the active input is still identifiable.
        let inputOutline: NSColor?
        let inputOutlineWidth: CGFloat
        if isInputFocused {
            inputOutline = accent.withAlphaComponent(isHighContrast ? 0.95 : 0.75)
            inputOutlineWidth = 1.5
        } else {
            inputOutline = isHighContrast ? hcOutline : nil
            inputOutlineWidth = 1.0
        }
        inputSurface.apply(
            style: glassStyle,
            tint: tint,
            reduceTransparency: reduceTransparency,
            outline: inputOutline,
            outlineWidth: inputOutlineWidth,
            scrim: scrim
        )

        responseSurface.apply(
            style: glassStyle,
            tint: tint,
            reduceTransparency: reduceTransparency,
            outline: isHighContrast ? NSColor.white.withAlphaComponent(0.35) : nil,
            scrim: scrim
        )

        historySurface.apply(
            style: glassStyle,
            tint: tint,
            reduceTransparency: reduceTransparency,
            outline: isHighContrast ? NSColor.white.withAlphaComponent(0.35) : nil,
            scrim: scrim
        )

        statusLabel.textColor = isHighContrast ? .white : NSColor.white.withAlphaComponent(0.95)
        commandTextField.textColor = isHighContrast ? .white : NSColor.white.withAlphaComponent(0.95)
        responseLabel.textColor = isHighContrast ? .white : NSColor.white.withAlphaComponent(0.95)
        capsuleDivider.layer?.backgroundColor = NSColor.white.withAlphaComponent(isHighContrast ? 0.28 : 0.10).cgColor

        inputPromptIcon.contentTintColor = accent.withAlphaComponent(0.90)

        if isTextInputExpanded {
            textInputToggleButton.contentTintColor = accent.withAlphaComponent(0.95)
        } else {
            textInputToggleButton.contentTintColor = NSColor.white.withAlphaComponent(isHighContrast ? 0.88 : 0.65)
        }
        historyToggleButton.contentTintColor = NSColor.white.withAlphaComponent(isHighContrast ? 0.90 : 0.68)

        cancelButton.layer?.borderColor = NSColor.white.withAlphaComponent(isHighContrast ? 0.40 : 0.18).cgColor
        confirmButton.layer?.borderColor = NSColor.systemGreen.withAlphaComponent(isHighContrast ? 0.90 : 0.65).cgColor
    }

    // MARK: - Geometry

    /// Transparent insets around the content so the edge-glow aura can glow outside the capsule on every side.
    /// Only the aura style needs them; orb, blob and bars stay inside the capsule and the HUD is compact.
    /// `HUDPanel` offsets top-anchored windows by the top inset so the capsule keeps its on-screen position.
    public var glowInsets: NSEdgeInsets {
        guard PearlAppearance.shared.voiceVisualStyle == .aura else { return NSEdgeInsets() }
        let pad = 22.0 * k
        return NSEdgeInsets(top: pad, left: pad, bottom: pad, right: pad)
    }

    /// Full window size for the current state: content plus `glowInsets`.
    public var desiredWindowSize: NSSize {
        let content = desiredContentSize()
        let insets = glowInsets
        return NSSize(
            width: content.width + insets.left + insets.right,
            height: content.height + insets.top + insets.bottom
        )
    }

    private var isInputShown: Bool { isTextInputExpanded && !isConfirmationActive }
    private var isResponseShown: Bool { responseText != nil && !isConfirmationActive }

    private var inputHeight: CGFloat { 40.0 * k }
    /// History panel height, excluding the capsule and any stacked bars (310 pt total when alone).
    private var historyHeight: CGFloat { (310.0 - 48.0 - 6.0) * k }

    private var responseFont: NSFont { hudFont(13) }

    /// Text width inside the response card for a given card width.
    private func responseTextWidth(cardWidth: CGFloat) -> CGFloat {
        cardWidth - 24 * k - 8
    }

    /// Full measured height of the answer at this card width (no line cap).
    private func responseTextHeight(cardWidth: CGFloat) -> CGFloat {
        guard let text = responseText else { return 0 }
        return Self.measuredHeight(text, font: responseFont, width: responseTextWidth(cardWidth: cardWidth) - 4)
    }

    /// Long answers get the "Show more" row: anything taller than the collapsed three lines.
    private func responseNeedsDisclosure(cardWidth: CGFloat) -> Bool {
        responseTextHeight(cardWidth: cardWidth) > Self.collapsedResponseLines * Self.lineHeight(for: responseFont) + 4
    }

    static let collapsedResponseLines: CGFloat = 3
    static let expandedResponseLines: CGFloat = 8

    /// Card height. Collapsed answers show three lines, expanded answers eight and then scroll. The disclosure row
    /// adds 18 pt when the answer is longer than the collapsed height.
    private func responseCardHeight(cardWidth: CGFloat) -> CGFloat {
        guard responseText != nil else { return 0 }
        let font = responseFont
        let textHeight = responseTextHeight(cardWidth: cardWidth)
        let lines = responseCollapsed ? Self.collapsedResponseLines : Self.expandedResponseLines
        let maxTextHeight = lines * Self.lineHeight(for: font) + 4
        let disclosure: CGFloat = responseNeedsDisclosure(cardWidth: cardWidth) ? 18 * k : 0
        return min(textHeight, maxTextHeight) + 20 * k + disclosure
    }

    /// The plan card hides while a confirmation banner owns the capsule.
    private var isAgentCardVisible: Bool { isAgentPlanShown && !isConfirmationActive }

    /// Fixed-height estimate: header, one row per step (up to eight), message line and buttons.
    private func agentCardHeight() -> CGFloat {
        let rows = CGFloat(min(max(agentPlanModel.steps.count, 1), 8))
        return (96 + rows * 20) * k
    }

    /// Shows or hides the plan card in the HUD stack. Callers must sync the window frame afterwards.
    public func setAgentPlanShown(_ shown: Bool) {
        isAgentPlanShown = shown
        agentPlanHost.isHidden = !isAgentCardVisible
        needsLayout = true
    }

    private func desiredContentSize() -> NSSize {
        let k = self.k
        let gap = 6.0 * k
        let capsuleHeight = (isConfirmationActive ? 56.0 : 48.0) * k
        let width: CGFloat
        if isConfirmationActive {
            width = 460.0 * k
        } else if isTextInputExpanded || isHistoryExpanded {
            width = 420.0 * k
        } else {
            width = 400.0 * k
        }
        var height = capsuleHeight
        if isInputShown { height += gap + inputHeight }
        if isResponseShown { height += gap + responseCardHeight(cardWidth: width) }
        if isAgentCardVisible { height += gap + agentCardHeight() }
        if isHistoryExpanded { height += gap + historyHeight }
        return NSSize(width: width, height: height)
    }

    // MARK: - Layout Updates

    public override func layout() {
        super.layout()
        updateLayoutFrames()
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateLayoutFrames()
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        // The glow insets are not interactive: clicks there fall through to nothing.
        let local = convert(point, from: superview)
        guard glassContainer.frame.contains(local) else { return nil }
        return super.hitTest(point)
    }

    /// Lays out all glass surfaces and their contents. Content is placed inside `glowInsets`, and every
    /// dimension is multiplied by `k` (the `PearlAppearance.hudSize` scale) so it matches `HUDPanel` geometry.
    private func updateLayoutFrames() {
        let k = self.k
        let insets = glowInsets
        let contentW = max(0, bounds.width - insets.left - insets.right)
        let contentH = max(0, bounds.height - insets.top - insets.bottom)
        let contentRect = NSRect(x: insets.left, y: insets.top, width: contentW, height: contentH)

        glassContainer.frame = contentRect
        glassLayer.frame = NSRect(origin: .zero, size: contentRect.size)
        voiceAuraView.frame = bounds

        let currentWidth = contentW
        // Measure cards at the width the window is animating to, not the lagging bounds, so text does not jump.
        let targetWidth = desiredContentSize().width
        let gap = 6.0 * k
        let capsuleHeight: CGFloat = (isConfirmationActive ? 56.0 : 48.0) * k
        let bottomAnchored = PearlAppearance.shared.hudPosition == .bottomCenter
        let inputShown = isInputShown
        let responseShown = isResponseShown
        let cardHeight: CGFloat = responseShown ? responseCardHeight(cardWidth: targetWidth) : 0
        let agentShown = isAgentCardVisible
        let agentHeight: CGFloat = agentShown ? agentCardHeight() : 0
        var agentY: CGFloat = 0

        // In bottom-center mode the capsule is pinned to the bottom edge and the stack grows upward.
        let capsuleY: CGFloat = bottomAnchored ? max(0, contentH - capsuleHeight) : 0
        capsuleSurface.frame = NSRect(x: 0, y: capsuleY, width: currentWidth, height: capsuleHeight)
        capsuleSurface.setCornerRadius(capsuleHeight / 2.0)

        // Vertical stack: input bar, then response card, then history.
        var inputY: CGFloat = 0
        var cardY: CGFloat = 0
        var historyY: CGFloat = 0
        var historyH: CGFloat = 0
        if bottomAnchored {
            var edge = capsuleY - gap
            if inputShown {
                inputY = edge - inputHeight
                edge = inputY - gap
            }
            if responseShown {
                cardY = edge - cardHeight
                edge = cardY - gap
            }
            if agentShown {
                agentY = edge - agentHeight
                edge = agentY - gap
            }
            historyY = 0
            historyH = max(60 * k, edge)
        } else {
            var y = capsuleHeight + gap
            if inputShown {
                inputY = y
                y += inputHeight + gap
            }
            if responseShown {
                cardY = y
                y += cardHeight + gap
            }
            if agentShown {
                agentY = y
                y += agentHeight + gap
            }
            historyY = y
            historyH = historyHeight
        }

        // 1. Capsule contents
        if isConfirmationActive {
            // Confirmation layout
            statusLabel.isHidden = true
            badgeLabel.isHidden = true
            capsuleDivider.isHidden = true
            textInputToggleButton.isHidden = true
            historyToggleButton.isHidden = true

            confirmationContainer.isHidden = false
            confirmationContainer.frame = NSRect(x: 14 * k, y: 0, width: currentWidth - 28 * k, height: capsuleHeight)

            let containerW = confirmationContainer.bounds.width
            let cancelWidth: CGFloat = 86.0 * k
            let confirmWidth: CGFloat = 102.0 * k
            let btnSpacing: CGFloat = 8.0 * k
            let buttonsTotalWidth = cancelWidth + confirmWidth + btnSpacing
            let leftTextWidth = max(90.0 * k, containerW - buttonsTotalWidth - 12.0 * k)

            confirmationIcon.frame = NSRect(x: 2 * k, y: 9 * k, width: 14 * k, height: 14 * k)
            confirmationBadge.frame = NSRect(x: 20 * k, y: 8 * k, width: 76 * k, height: 15 * k)
            confirmationToolLabel.frame = NSRect(x: 98 * k, y: 8 * k, width: max(40 * k, leftTextWidth - 98 * k), height: 15 * k)
            confirmationPromptLabel.frame = NSRect(x: 2 * k, y: 27 * k, width: leftTextWidth, height: 18 * k)

            let cancelX = containerW - buttonsTotalWidth
            let confirmX = containerW - confirmWidth

            cancelButton.frame = NSRect(x: cancelX, y: (capsuleHeight - 28 * k) / 2.0, width: cancelWidth, height: 28 * k)
            confirmButton.frame = NSRect(x: confirmX, y: (capsuleHeight - 28 * k) / 2.0, width: confirmWidth, height: 28 * k)
        } else {
            // Standard layout
            let showCloudBadge = !badgeLabel.stringValue.isEmpty
            statusLabel.isHidden = false
            badgeLabel.isHidden = !showCloudBadge
            capsuleDivider.isHidden = false
            textInputToggleButton.isHidden = false
            historyToggleButton.isHidden = false
            confirmationContainer.isHidden = true

            let rightAreaWidth: CGFloat = 74.0 * k
            let badgeWidth: CGFloat = showCloudBadge ? 92.0 * k : 0.0
            let badgeGap: CGFloat = showCloudBadge ? 8.0 * k : 0.0
            let statusWidth = max(60 * k, currentWidth - 68 * k - rightAreaWidth - badgeWidth - badgeGap - 6 * k)

            statusLabel.frame = NSRect(x: 68 * k, y: (capsuleHeight - 20 * k) / 2.0, width: statusWidth, height: 20 * k)
            badgeLabel.frame = NSRect(x: 68 * k + statusWidth + 6 * k, y: (capsuleHeight - 16 * k) / 2.0, width: badgeWidth, height: 16 * k)
            capsuleDivider.frame = NSRect(x: currentWidth - 68 * k, y: (capsuleHeight - 20 * k) / 2.0, width: 1.0, height: 20.0 * k)
            textInputToggleButton.frame = NSRect(x: currentWidth - 60 * k, y: (capsuleHeight - 24 * k) / 2.0, width: 24 * k, height: 24 * k)
            historyToggleButton.frame = NSRect(x: currentWidth - 32 * k, y: (capsuleHeight - 24 * k) / 2.0, width: 24 * k, height: 24 * k)
        }

        // Voice visuals: the aura hugs the capsule; orb, blob and bars sit in the left indicator slot.
        // The slot is hidden while the confirmation banner owns the capsule.
        let capsuleInHost = capsuleSurface.frame.offsetBy(dx: contentRect.minX, dy: contentRect.minY)
        voiceState.capsuleRect = capsuleInHost
        voiceState.capsuleCornerRadius = capsuleHeight / 2.0
        let slotInCapsule: NSRect
        if PearlAppearance.shared.voiceVisualStyle == .orb {
            let orbDiameter = 40 * k
            slotInCapsule = NSRect(x: 14 * k, y: (capsuleHeight - orbDiameter) / 2.0, width: orbDiameter, height: orbDiameter)
        } else {
            slotInCapsule = NSRect(x: 16 * k, y: (capsuleHeight - 28 * k) / 2.0, width: 42 * k, height: 28 * k)
        }
        voiceState.slotRect = isConfirmationActive
            ? .zero
            : slotInCapsule.offsetBy(dx: capsuleInHost.minX, dy: capsuleInHost.minY)

        // 2. Compact Text Input Bar
        if inputShown {
            inputSurface.isHidden = false
            inputSurface.frame = NSRect(x: 0, y: inputY, width: currentWidth, height: inputHeight)
            inputSurface.setCornerRadius(12.0 * k)
            inputContentView.frame = NSRect(x: 0, y: 0, width: currentWidth, height: inputHeight)
            inputPromptIcon.frame = NSRect(x: 12 * k, y: (inputHeight - 14 * k) / 2.0, width: 14 * k, height: 14 * k)
            commandTextField.frame = NSRect(x: 32 * k, y: (inputHeight - 20 * k) / 2.0, width: max(80 * k, currentWidth - 32 * k - 42 * k), height: 20 * k)
            commandSubmitButton.frame = NSRect(x: currentWidth - 36 * k, y: (inputHeight - 26 * k) / 2.0, width: 26 * k, height: 26 * k)
        } else {
            inputSurface.isHidden = true
        }

        // 2b. Agent plan card
        agentPlanHost.isHidden = !agentShown
        if agentShown {
            agentPlanHost.frame = NSRect(x: 0, y: agentY, width: currentWidth, height: agentHeight)
        }

        // 3. Response card: wrapped text, scrolls past eight lines
        if responseShown {
            responseSurface.isHidden = false
            responseSurface.frame = NSRect(x: 0, y: cardY, width: currentWidth, height: cardHeight)
            responseSurface.setCornerRadius(14 * k)
            let textWidth = responseTextWidth(cardWidth: currentWidth)
            let textHeight = Self.measuredHeight(responseText ?? "", font: responseFont, width: textWidth - 4)
            let hasDisclosure = responseNeedsDisclosure(cardWidth: targetWidth)
            let disclosureRow: CGFloat = hasDisclosure ? 18 * k : 0
            let visibleHeight = max(20 * k, cardHeight - 20 * k - disclosureRow)
            responseScrollView.frame = NSRect(x: 12 * k, y: 10 * k, width: currentWidth - 24 * k, height: visibleHeight)
            responseDocumentView.frame = NSRect(x: 0, y: 0, width: currentWidth - 24 * k, height: max(textHeight, visibleHeight))
            responseLabel.frame = NSRect(x: 4, y: 0, width: textWidth, height: textHeight)
            responseDisclosureButton.isHidden = !hasDisclosure
            responseDisclosureButton.frame = NSRect(x: currentWidth - 124 * k, y: cardHeight - 17 * k, width: 112 * k, height: 16 * k)
        } else {
            responseSurface.isHidden = true
        }

        // 4. Expandable History Panel (header at top, scroll area below)
        if isHistoryExpanded {
            historySurface.isHidden = false
            historySurface.frame = NSRect(x: 0, y: historyY, width: currentWidth, height: historyH)
            historySurface.setCornerRadius(14.0 * k)

            historyHeaderLabel.frame = NSRect(x: 14 * k, y: 10 * k, width: 120 * k, height: 18 * k)
            historyCountBadge.alignment = .right
            historyCountBadge.frame = NSRect(x: currentWidth - 124 * k, y: 11 * k, width: 86 * k, height: 16 * k)
            historyCollapseButton.frame = NSRect(x: currentWidth - 32 * k, y: 9 * k, width: 20 * k, height: 20 * k)

            historyScrollView.frame = NSRect(x: 10 * k, y: 34 * k, width: currentWidth - 20 * k, height: max(20 * k, historyH - 44 * k))
            // Cards are rebuilt only when the turns, the appearance or the width changed, not on every layout pass.
            let historyWidth = targetWidth - 20 * k
            if historyNeedsRender || abs(renderedHistoryWidth - historyWidth) > 0.5 {
                renderHistoryCards(width: historyWidth)
            }
        } else {
            historySurface.isHidden = true
        }
    }

    // MARK: - Voice Visual Controls

    /// Sets the voice phase. Entering `.listening` clears any response card and shows "Listening...".
    /// Phases other than `.speaking` clear the response card.
    public func setVoicePhase(_ phase: VoicePhase) {
        voicePhase = phase
        voiceState.phase = phase
        if phase != .speaking {
            responseText = nil
            responseLabel.stringValue = ""
            responseCollapsed = true
        }
        if phase == .listening {
            applyStatusLabel("Listening...")
        }
        voiceAuraView.setAccessibilityLabel(Self.orbAccessibilityLabel(for: phase))
        updateLayoutFrames()
    }

    private static func orbAccessibilityLabel(for phase: VoicePhase) -> String {
        switch phase {
        case .idle: return "Pearl idle"
        case .listening: return "Pearl listening"
        case .thinking: return "Pearl thinking"
        case .speaking: return "Pearl speaking"
        }
    }

    /// Feeds a microphone or activity level (0...1) to the voice visuals. Smoothed internally.
    public func updateAudioLevel(_ level: CGFloat) {
        voiceState.setLevel(Double(level))
    }

    public func startThinkingAnimation() {
        setVoicePhase(.thinking)
    }

    public func stopAnimation() {
        setVoicePhase(.idle)
    }

    // MARK: - Public State Controls

    /// Live speech partials arrive here. While listening or idle, the text is not rendered unless
    /// `showUserTranscript` is enabled: listening shows "Listening..." and idle keeps the current line.
    /// While thinking or speaking, the text is shown as a status line.
    public func setStatusText(_ text: String) {
        switch voicePhase {
        case .listening, .idle:
            guard showUserTranscript else {
                if voicePhase == .listening { applyStatusLabel("Listening...") }
                return
            }
            applyStatusLabel(text)
        case .thinking, .speaking:
            applyStatusLabel(text)
        }
    }

    private func applyStatusLabel(_ text: String) {
        statusLabel.stringValue = text
        statusLabel.toolTip = text
    }

    /// Shows status or response text for `phase`. Text that fits in the capsule stays there. Longer or
    /// multi-line text while speaking goes to the response card below the capsule, wrapped and scrollable.
    public func presentStatus(_ text: String, phase: VoicePhase) {
        let wasShowingCard = responseText != nil
        setVoicePhase(phase)
        if phase == .speaking, needsResponseCard(text) {
            // Compact-first: the capsule carries the first sentence and the card carries the full answer, which
            // doubles as the caption for speech. With captions off the card is not shown and the capsule keeps the sentence.
            let captionsOn = VoicePreferences.captionsEnabled
            if captionsOn {
                responseText = text
                responseLabel.stringValue = text
                // A new answer starts collapsed; a streaming update keeps whatever the user chose.
                if !wasShowingCard { responseCollapsed = true }
                if !wasShowingCard { updateDisclosureButton() }
            } else {
                responseText = nil
                responseLabel.stringValue = ""
            }
            applyStatusLabel(Self.firstSentence(of: text))
        } else {
            responseText = nil
            responseLabel.stringValue = ""
            applyStatusLabel(text)
        }
        updateLayoutFrames()
    }

    /// The first sentence (or first line) of an answer, shortened to `limit` characters at a word boundary.
    static func firstSentence(of text: String, limit: Int = 140) -> String {
        let flat = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var cut = flat.endIndex
        if let newline = flat.firstIndex(where: { $0.isNewline }) {
            cut = newline
        }
        var index = flat.startIndex
        while index < cut {
            let character = flat[index]
            if character == "." || character == "!" || character == "?" {
                let next = flat.index(after: index)
                if next == flat.endIndex || flat[next] == " " {
                    cut = next
                    break
                }
            }
            index = flat.index(after: index)
        }
        var sentence = String(flat[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
        if sentence.count > limit {
            let prefix = sentence.prefix(limit)
            if let space = prefix.lastIndex(of: " ") {
                sentence = String(prefix[..<space]) + "…"
            } else {
                sentence = String(prefix) + "…"
            }
        }
        return sentence.isEmpty ? flat : sentence
    }

    /// Shows or clears the "Follow up…" hint in the badge slot while the HUD waits for a follow-up.
    public func setFollowUpHint(_ on: Bool) {
        if on {
            badgeLabel.stringValue = Self.followUpHintText
            badgeLabel.textColor = NSColor.white.withAlphaComponent(0.55)
            badgeLabel.font = hudFont(10, .medium, mono: true)
        } else if badgeLabel.stringValue == Self.followUpHintText {
            badgeLabel.stringValue = ""
        }
        badgeLabel.isHidden = badgeLabel.stringValue.isEmpty
        updateLayoutFrames()
    }

    private func needsResponseCard(_ text: String) -> Bool {
        if text.contains("\n") { return true }
        let font = statusLabel.font ?? hudFont(13.5, .medium)
        let width = (text as NSString).size(withAttributes: [.font: font]).width
        return width > 246.0 * k
    }

    public func setTierBadge(_ badgeText: String, isLocal: Bool = true) {
        let lower = badgeText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isLocalOrSuppressed = isLocal || lower.isEmpty || lower == "on device" || lower == "ready" || lower == "t1 local"
        if isLocalOrSuppressed {
            badgeLabel.stringValue = ""
            badgeLabel.isHidden = true
        } else {
            badgeLabel.stringValue = badgeText
            badgeLabel.textColor = NSColor.systemTeal
            badgeLabel.isHidden = false
        }
        updateLayoutFrames()
    }

    // MARK: - Compact Text Command Bar Controls

    public func setTextInputExpanded(_ expanded: Bool) {
        isTextInputExpanded = expanded
        if !expanded {
            isInputFocused = false
        }
        applyAccessibilityAppearance()
        updateLayoutFrames()
    }

    public func toggleTextInput() {
        guard !isConfirmationActive else { return }
        setTextInputExpanded(!isTextInputExpanded)
        onToggleTextInputRequested?()
    }

    @objc private func handleTextInputToggleClicked() {
        toggleTextInput()
    }

    @objc private func handleSubmitClicked() {
        submitCommandField()
    }

    private func submitCommandField() {
        let trimmed = commandTextField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        commandTextField.stringValue = ""
        setTextInputExpanded(false)
        onToggleTextInputRequested?()
        onSubmitTextQuery?(trimmed)
    }

    // MARK: - NSTextFieldDelegate

    public func controlTextDidBeginEditing(_ obj: Notification) {
        isInputFocused = true
        applyAccessibilityAppearance()
    }

    public func controlTextDidEndEditing(_ obj: Notification) {
        isInputFocused = false
        applyAccessibilityAppearance()
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            submitCommandField()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            setTextInputExpanded(false)
            onToggleTextInputRequested?()
            return true
        }
        // Down arrow opens history only from an empty field, so it still moves the caret in a typed query.
        if commandSelector == #selector(NSResponder.moveDown(_:)),
           commandTextField.stringValue.isEmpty {
            toggleHistory()
            return true
        }
        return false
    }

    // MARK: - Interactive Tool Confirmation Banner

    /// Presents an interactive prompt inside the HUD capsule for tool proposals requiring confirmation.
    public func presentToolConfirmation(
        toolName: String,
        prompt: String,
        tier: String = "T2",
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        isConfirmationActive = true
        isTextInputExpanded = false
        isInputFocused = false
        pendingConfirmAction = onConfirm
        pendingCancelAction = onCancel

        confirmationBadge.stringValue = "\(tier) CONFIRM"
        confirmationToolLabel.stringValue = toolName
        confirmationPromptLabel.stringValue = prompt
        confirmationPromptLabel.toolTip = "\(toolName): \(prompt)"

        setVoicePhase(.idle)
        applyAccessibilityAppearance()
        updateLayoutFrames()
    }

    public func dismissToolConfirmation() {
        isConfirmationActive = false
        pendingConfirmAction = nil
        pendingCancelAction = nil
        updateLayoutFrames()
    }

    @objc private func handleConfirmClicked() {
        let action = pendingConfirmAction
        dismissToolConfirmation()
        onConfirmationResolved?()
        action?()
    }

    @objc private func handleCancelClicked() {
        let action = pendingCancelAction
        dismissToolConfirmation()
        onConfirmationResolved?()
        action?()
    }

    // MARK: - Conversation History Management

    public func setHistoryExpanded(_ expanded: Bool) {
        isHistoryExpanded = expanded
        if expanded { historyNeedsRender = true }
        let chevronConfig = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        historyToggleButton.image = NSImage(
            systemSymbolName: expanded ? "chevron.up" : "chevron.down",
            accessibilityDescription: expanded ? "Collapse History" : "Expand History"
        )?.withSymbolConfiguration(chevronConfig)
        updateLayoutFrames()
    }

    public func toggleHistory() {
        setHistoryExpanded(!isHistoryExpanded)
        onToggleHistoryRequested?()
    }

    @objc private func handleHistoryToggleClicked() {
        toggleHistory()
    }

    /// Appends a finished turn, keeps the last `maxTurnRecords` and saves them to `history.json`.
    public func addTurnRecord(_ record: HUDTurnRecord) {
        turnRecords.append(record)
        if turnRecords.count > Self.maxTurnRecords {
            turnRecords.removeFirst(turnRecords.count - Self.maxTurnRecords)
        }
        HUDHistoryStore.save(turnRecords)
        historyNeedsRender = true
        updateHistoryCountBadge()
        if isHistoryExpanded {
            updateLayoutFrames()
        }
    }

    private func updateHistoryCountBadge() {
        historyCountBadge.stringValue = "\(turnRecords.count) turn\(turnRecords.count == 1 ? "" : "s")"
    }

    /// Day title for a history group: "Today", "Yesterday", or a medium date.
    private static func dayGroupTitle(for date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return dayGroupFormatter.string(from: date)
    }

    private static let dayGroupFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .none
        return df
    }()

    /// Renders history entries, newest first, under date-group headers. Honors `PearlAppearance.showHistoryCards`:
    /// cards when true, plain rows with hairline dividers when false. Assistant text wraps in full; each card grows to fit it.
    /// Called from layout only when the turns, the appearance or the width changed.
    private func renderHistoryCards(width: CGFloat) {
        let k = self.k
        historyDocumentView.subviews.forEach { $0.removeFromSuperview() }
        historyNeedsRender = false
        renderedHistoryWidth = width

        let contentWidth = max(0, width)
        var currentY: CGFloat = 4.0 * k
        let cardSpacing: CGFloat = 8.0 * k
        let minCardHeight: CGFloat = 76.0 * k
        let showCards = PearlAppearance.shared.showHistoryCards
        let assistantFont = hudFont(12.5, .medium)

        if turnRecords.isEmpty {
            let emptyLabel = NSTextField(labelWithString: "No recent conversation turns")
            emptyLabel.font = hudFont(12)
            emptyLabel.textColor = NSColor.white.withAlphaComponent(0.42)
            emptyLabel.alignment = .center
            emptyLabel.frame = NSRect(x: 0, y: 48 * k, width: contentWidth, height: 20 * k)
            historyDocumentView.addSubview(emptyLabel)
            historyDocumentView.frame = NSRect(x: 0, y: 0, width: contentWidth, height: 120 * k)
            return
        }

        let calendar = Calendar.current
        var currentDay: Date?
        for record in turnRecords.reversed() {
            let day = calendar.startOfDay(for: record.timestamp)
            if currentDay != day {
                currentDay = day
                let header = NSTextField(labelWithString: Self.dayGroupTitle(for: record.timestamp))
                header.font = hudFont(10.5, .semibold)
                header.textColor = NSColor.white.withAlphaComponent(0.50)
                header.frame = NSRect(x: 10 * k, y: currentY, width: contentWidth - 20 * k, height: 16 * k)
                historyDocumentView.addSubview(header)
                currentY += 18 * k
            }

            let textWidth = contentWidth - 20 * k - 4
            let assistantHeight = Self.measuredHeight(record.assistantText, font: assistantFont, width: textWidth)
            let cardHeight = max(minCardHeight, 42 * k + assistantHeight + 14 * k)

            let cardView = FlippedView()
            cardView.wantsLayer = true
            if showCards {
                cardView.layer?.cornerRadius = 10.0 * k
                cardView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
                cardView.layer?.borderWidth = 1.0
                cardView.layer?.borderColor = NSColor.white.withAlphaComponent(0.09).cgColor
            } else {
                let divider = NSView(frame: NSRect(x: 10 * k, y: cardHeight - 1.0, width: contentWidth - 20 * k, height: 1.0))
                divider.wantsLayer = true
                divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
                cardView.addSubview(divider)
            }

            // Top metadata row: Timestamp left, optional Cloud tag + tabular Latency right
            let timeStr = timestampFormatter.string(from: record.timestamp)
            let timeLabel = NSTextField(labelWithString: timeStr)
            timeLabel.font = hudFont(10, mono: true)
            timeLabel.textColor = NSColor.white.withAlphaComponent(0.42)
            timeLabel.frame = NSRect(x: 10 * k, y: 7 * k, width: 64 * k, height: 14 * k)
            cardView.addSubview(timeLabel)

            if !record.isLocal, let badgeText = record.badgeLabel, !badgeText.isEmpty {
                let badgeView = NSTextField(labelWithString: badgeText)
                badgeView.font = hudFont(9.5, .medium, mono: true)
                badgeView.textColor = NSColor.systemTeal
                badgeView.frame = NSRect(x: 78 * k, y: 7 * k, width: 160 * k, height: 14 * k)
                cardView.addSubview(badgeView)
            }

            if let lat = record.latencyMs {
                let latLabel = NSTextField(labelWithString: String(format: "%.0f ms", lat))
                latLabel.font = hudFont(10, mono: true)
                latLabel.textColor = NSColor.white.withAlphaComponent(0.40)
                latLabel.alignment = .right
                latLabel.frame = NSRect(x: contentWidth - 82 * k, y: 7 * k, width: 72 * k, height: 14 * k)
                cardView.addSubview(latLabel)
            }

            // User prompt row (one line of the captured request, from history only)
            let userLabel = NSTextField(labelWithString: "› \(record.userText)")
            userLabel.font = hudFont(11.5)
            userLabel.textColor = NSColor.white.withAlphaComponent(0.58)
            userLabel.lineBreakMode = .byTruncatingTail
            userLabel.frame = NSRect(x: 10 * k, y: 24 * k, width: contentWidth - 20 * k, height: 16 * k)
            cardView.addSubview(userLabel)

            // Assistant response: wraps in full, no truncation
            let assistantLabel = NSTextField(wrappingLabelWithString: record.assistantText)
            assistantLabel.font = assistantFont
            assistantLabel.textColor = NSColor.white.withAlphaComponent(0.94)
            assistantLabel.maximumNumberOfLines = 0
            assistantLabel.lineBreakMode = .byWordWrapping
            assistantLabel.frame = NSRect(x: 10 * k, y: 42 * k, width: contentWidth - 20 * k, height: assistantHeight)
            cardView.addSubview(assistantLabel)

            cardView.frame = NSRect(x: 0, y: currentY, width: contentWidth, height: cardHeight)
            historyDocumentView.addSubview(cardView)

            currentY += cardHeight + cardSpacing
        }

        historyDocumentView.frame = NSRect(x: 0, y: 0, width: contentWidth, height: currentY)
    }

    // MARK: - Keyboard Event Handling

    /// Handles Return and Escape while a confirmation banner is up. Return and Escape cancel (the safe default);
    /// Command+Return confirms. Returns true when the key was consumed.
    private func handleConfirmationKey(_ event: NSEvent) -> Bool {
        guard isConfirmationActive else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 36, 76: // Return / Enter
            if flags.contains(.command) {
                handleConfirmClicked()
            } else {
                handleCancelClicked()
            }
            return true
        case 53: // Escape
            handleCancelClicked()
            return true
        default:
            return false
        }
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleConfirmationKey(event) {
            return true
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased()
        if flags == .command, key == "t", !isConfirmationActive {
            onUserInteraction?()
            toggleTextInput()
            return true
        }
        // Cmd+Y opens or closes conversation history.
        if flags == .command, key == "y", !isConfirmationActive {
            onUserInteraction?()
            toggleHistory()
            return true
        }
        // Cmd+Down expands or collapses a long answer.
        if flags == .command, event.keyCode == 125, responseText != nil, !isConfirmationActive {
            toggleResponseExpanded()
            return true
        }

        return super.performKeyEquivalent(with: event)
    }

    public override func keyDown(with event: NSEvent) {
        onUserInteraction?()

        if handleConfirmationKey(event) {
            return
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.isEmpty, event.charactersIgnoringModifiers == "/", !isConfirmationActive, !isTextInputExpanded {
            setTextInputExpanded(true)
            onToggleTextInputRequested?()
            return
        }

        switch event.keyCode {
        case 53: // Escape: close the text input, then history, then hand off to the panel (which stops the turn)
            if isTextInputExpanded {
                setTextInputExpanded(false)
                onToggleTextInputRequested?()
            } else if isHistoryExpanded {
                toggleHistory()
            } else {
                onDismissRequested?()
            }
        case 125: // Down arrow: open history, unless a typed query is in progress
            if !isTextInputExpanded && !isConfirmationActive {
                toggleHistory()
            } else {
                super.keyDown(with: event)
            }
        default:
            // Tab is left alone so it moves focus between the HUD controls.
            super.keyDown(with: event)
        }
    }
}
