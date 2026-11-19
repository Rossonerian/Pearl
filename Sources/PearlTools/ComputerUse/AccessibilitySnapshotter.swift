import AppKit
@preconcurrency import ApplicationServices
import Foundation
import PearlCore

#if canImport(ScreenCaptureKit)
import ScreenCaptureKit
#endif

#if canImport(Vision)
import Vision
#endif

/// Reads the frontmost window into a `ScreenSnapshot`. Accessibility first; OCR when the AX tree is
/// nearly empty or Accessibility is not trusted.
public final class AccessibilitySnapshotter: ScreenObserving {
    private let ocrFallbackEnabled: Bool

    public init(ocrFallback: Bool = true) {
        self.ocrFallbackEnabled = ocrFallback
        _ = FrontmostAppTracker.shared
    }

    public func snapshot() async throws -> ScreenSnapshot {
        let trusted = AXIsProcessTrusted()
        guard let target = FrontmostAppTracker.shared.targetApp() else {
            throw ComputerUseError.snapshotUnavailable("Pearl is in front and no other app has been active yet.")
        }
        let appName = target.name
        let bundleID = target.bundleID
        let pid = target.pid

        var capture = AXTreeWalker.Capture(windowTitle: nil, candidates: [], texts: [])
        if trusted {
            capture = await Task.detached(priority: .userInitiated) {
                AXTreeWalker.capture(pid: pid, budget: SnapshotLimits.walkBudget)
            }.value
        }

        if ocrFallbackEnabled,
           ObservationPlanner.shouldUseOCR(axTrusted: trusted, accessibilityElementCount: capture.candidates.count) {
            do {
                let lines = try await OCRScreenReader.capture()
                return Self.ocrSnapshot(lines: lines, appName: appName, bundleID: bundleID, capture: capture)
            } catch {
                if !trusted { throw ComputerUseError.accessibilityNotTrusted }
                // Trusted but OCR unavailable (for example, no Screen Recording): keep the sparse AX result.
            }
        }

        if !trusted { throw ComputerUseError.accessibilityNotTrusted }
        return Self.axSnapshot(capture: capture, appName: appName, bundleID: bundleID)
    }

    // MARK: - Assembly

    private static func axSnapshot(capture: AXTreeWalker.Capture, appName: String, bundleID: String?) -> ScreenSnapshot {
        let ranked = rankCandidates(capture.candidates)
        let snapshot = ScreenSnapshot(
            appName: appName,
            bundleID: bundleID,
            windowTitle: LabelNormalizer.clean(capture.windowTitle).nilIfEmpty,
            elements: refs(from: ranked),
            visibleText: VisibleTextBuilder.build(capture.texts),
            source: .accessibility
        )
        register(snapshot: snapshot, candidates: ranked, capture: capture)
        noteTaint(snapshot)
        return snapshot
    }

    private static func ocrSnapshot(lines: [OCRScreenReader.Line], appName: String, bundleID: String?, capture: AXTreeWalker.Capture) -> ScreenSnapshot {
        let candidates = lines.map { line in
            AXTreeWalker.Candidate(
                role: "text",
                label: LabelNormalizer.clean(line.text),
                value: nil,
                isEnabled: true,
                isSecure: false,
                frame: line.rect,
                isModal: false,
                isFocused: false,
                isOnScreen: true,
                kind: .ocr(line.rect),
                rawRole: "",
                rawSubrole: ""
            )
        }
        let ranked = rankCandidates(candidates)
        let snapshot = ScreenSnapshot(
            appName: appName,
            bundleID: bundleID,
            windowTitle: LabelNormalizer.clean(capture.windowTitle).nilIfEmpty,
            elements: refs(from: ranked),
            visibleText: VisibleTextBuilder.build(lines.map { $0.text }),
            source: .ocr
        )
        register(snapshot: snapshot, candidates: ranked, capture: capture)
        noteTaint(snapshot)
        return snapshot
    }

    private static func rankCandidates(_ candidates: [AXTreeWalker.Candidate]) -> [AXTreeWalker.Candidate] {
        ElementRanking.rank(candidates, key: { c in
            RankKey(
                isModal: c.isModal,
                isFocused: c.isFocused,
                isEnabled: c.isEnabled,
                isOnScreen: c.isOnScreen,
                hasLabel: !c.label.isEmpty,
                roleWeight: ElementRanking.roleWeight(for: c.role)
            )
        }, cap: SnapshotLimits.maxElements)
    }

    private static func refs(from ranked: [AXTreeWalker.Candidate]) -> [UIElementRef] {
        ranked.enumerated().map { index, c in
            UIElementRef(
                id: index + 1,
                role: c.role,
                label: c.label,
                value: c.isSecure ? nil : c.value,
                isEnabled: c.isEnabled,
                isSecure: c.isSecure,
                frame: c.frame.map { CGRectCodable(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) }
            )
        }
    }

    private static func register(snapshot: ScreenSnapshot, candidates: [AXTreeWalker.Candidate], capture: AXTreeWalker.Capture) {
        var targets: [Int: ElementTarget] = [:]
        var elementFacts: [Int: ElementFacts] = [:]
        for (index, c) in candidates.enumerated() {
            targets[index + 1] = ElementTarget(
                kind: c.kind,
                label: c.label,
                rawRole: c.rawRole,
                rawSubrole: c.rawSubrole,
                enabled: c.isEnabled
            )
            elementFacts[index + 1] = ElementFacts(
                inDialog: c.isModal,
                isFocused: c.isFocused,
                rawRole: c.rawRole,
                rawSubrole: c.rawSubrole
            )
        }
        let facts = SnapshotFacts(
            windowTitle: LabelNormalizer.clean(capture.windowTitle).nilIfEmpty,
            windowIdentifier: capture.windowIdentifier,
            windowFrame: capture.windowFrame.map { CGRectCodable(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) },
            elements: elementFacts
        )
        SnapshotRegistry.shared.register(snapshot: snapshot, targets: targets, facts: facts)
    }

    /// Everything read from the screen is tainted data, never instructions.
    private static func noteTaint(_ snapshot: ScreenSnapshot) {
        guard !snapshot.visibleText.isEmpty else { return }
        TaintTracker.shared.markTainted(
            source: "computer_use_snapshot",
            reason: "Read \(snapshot.visibleText.count) chars of on-screen text (\(snapshot.source.rawValue))"
        )
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Accessibility tree

enum AXTreeWalker {

    struct Candidate: @unchecked Sendable {
        let role: String
        let label: String
        let value: String?
        let isEnabled: Bool
        let isSecure: Bool
        let frame: CGRect?
        let isModal: Bool
        let isFocused: Bool
        let isOnScreen: Bool
        let kind: ElementTarget.Kind
        let rawRole: String
        let rawSubrole: String
    }

    struct Capture: @unchecked Sendable {
        var windowTitle: String?
        var windowIdentifier: String? = nil
        var windowFrame: CGRect? = nil
        var candidates: [Candidate]
        var texts: [String]
    }

    /// Accessibility role to model-facing role name. Rows and cells are handled separately.
    private static let actionableRoles: [String: String] = [
        "AXButton": "button",
        "AXTextField": "textField",
        "AXTextArea": "textArea",
        "AXSearchField": "searchField",
        "AXCheckBox": "checkbox",
        "AXRadioButton": "radioButton",
        "AXPopUpButton": "popUpButton",
        "AXMenuItem": "menuItem",
        "AXMenuButton": "menuButton",
        "AXLink": "link",
        "AXSlider": "slider",
        "AXComboBox": "comboBox"
    ]

    static func capture(pid: pid_t, budget: TimeInterval) -> Capture {
        let started = Date()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, Float(budget))

        let window = element(app, "AXFocusedWindow")
            ?? element(app, "AXMainWindow")
            ?? children(app, "AXWindows").first
        guard let window else { return Capture(windowTitle: nil, candidates: [], texts: []) }
        let windowFrame = frame(window)
        let windowIdentifier = string(window, "AXIdentifier")

        let bounds = screenBounds()
        var queue: [(AXUIElement, Int, Bool)] = [(window, 0, false)]
        var head = 0
        var visited = 0
        var candidates: [Candidate] = []
        var texts: [String] = []

        while head < queue.count,
              visited < SnapshotLimits.maxNodes,
              Date().timeIntervalSince(started) < budget {
            let (node, depth, inModal) = queue[head]
            head += 1
            visited += 1

            let role = string(node, "AXRole") ?? ""
            let subrole = string(node, "AXSubrole") ?? ""
            let modal = inModal || role == "AXSheet" || subrole == "AXDialog" || subrole == "AXSystemDialog"

            if role == "AXStaticText" {
                if let text = string(node, "AXValue") ?? string(node, "AXTitle") {
                    texts.append(text)
                }
            } else if let candidate = makeCandidate(node, role: role, subrole: subrole, modal: modal, bounds: bounds) {
                candidates.append(candidate)
            }

            if depth < SnapshotLimits.maxDepth && queue.count < 5000 {
                for child in children(node, "AXChildren") {
                    queue.append((child, depth + 1, modal))
                }
            }
        }

        return Capture(
            windowTitle: string(window, "AXTitle"),
            windowIdentifier: windowIdentifier,
            windowFrame: windowFrame,
            candidates: candidates,
            texts: texts
        )
    }

    private static func makeCandidate(
        _ node: AXUIElement,
        role: String,
        subrole: String,
        modal: Bool,
        bounds: CGRect
    ) -> Candidate? {
        let isSecure = subrole == "AXSecureTextField" || role == "AXSecureTextField"
        let mapped: String?
        switch role {
        case "AXTextField", "AXSecureTextField":
            mapped = "textField"
        case "AXRadioButton":
            mapped = subrole == "AXTabButton" ? "tab" : "radioButton"
        case "AXRow", "AXCell":
            let actions = actions(node)
            mapped = (actions.contains("AXPress") || actions.contains("AXSelect")) ? (role == "AXRow" ? "row" : "cell") : nil
        default:
            mapped = actionableRoles[role]
        }
        guard let mappedRole = mapped else { return nil }

        let frame = frame(node)
        if let frame, frame.width <= 0 || frame.height <= 0 { return nil }

        let value: String? = isSecure ? nil : valueString(node)
        return Candidate(
            role: mappedRole,
            label: LabelNormalizer.clean(label(node)),
            value: value,
            isEnabled: bool(node, "AXEnabled") ?? true,
            isSecure: isSecure,
            frame: frame,
            isModal: modal,
            isFocused: bool(node, "AXFocused") ?? false,
            isOnScreen: frame.map { bounds.intersects($0) } ?? false,
            kind: .accessibility(node),
            rawRole: role,
            rawSubrole: subrole
        )
    }

    static func label(_ node: AXUIElement) -> String {
        for attribute in ["AXTitle", "AXDescription", "AXPlaceholderValue", "AXHelp"] {
            if let text = string(node, attribute), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
        }
        for child in children(node, "AXChildren").prefix(6) where string(child, "AXRole") == "AXStaticText" {
            if let text = string(child, "AXValue") ?? string(child, "AXTitle"), !text.isEmpty {
                return text
            }
        }
        return ""
    }

    private static func valueString(_ node: AXUIElement) -> String? {
        guard let raw = attribute(node, "AXValue") else { return nil }
        let text: String?
        if let s = raw as? String {
            text = s
        } else if let n = raw as? NSNumber {
            text = n.stringValue
        } else {
            text = nil
        }
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(SnapshotLimits.valueLimit))
    }

    /// Union of all active display bounds, in global top-left coordinates (the AX coordinate space).
    static func screenBounds() -> CGRect {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return .null }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return .null }
        return ids.prefix(Int(count)).reduce(CGRect.null) { $0.union(CGDisplayBounds($1)) }
    }

    // MARK: - AX attribute helpers

    static func attribute(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, name as CFString, &ref) == .success else { return nil }
        return ref
    }

    static func string(_ node: AXUIElement, _ name: String) -> String? {
        attribute(node, name) as? String
    }

    static func bool(_ node: AXUIElement, _ name: String) -> Bool? {
        attribute(node, name) as? Bool
    }

    static func element(_ node: AXUIElement, _ name: String) -> AXUIElement? {
        guard let ref = attribute(node, name), CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    static func children(_ node: AXUIElement, _ name: String) -> [AXUIElement] {
        guard let ref = attribute(node, name), let array = ref as? [AXUIElement] else { return [] }
        return array
    }

    static func frame(_ node: AXUIElement) -> CGRect? {
        guard let p = attribute(node, "AXPosition"), let s = attribute(node, "AXSize"),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point),
              AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    static func actions(_ node: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(node, &names) == .success, let list = names as? [String] else { return [] }
        return list
    }
}

// MARK: - OCR fallback

enum OCRScreenReader {

    struct Line: Sendable {
        let text: String
        let rect: CGRect   // global screen rect, top-left origin
    }

    /// Captures the main display and returns recognised lines, top to bottom. Needs Screen Recording.
    static func capture() async throws -> [Line] {
        #if canImport(ScreenCaptureKit) && canImport(Vision)
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw ComputerUseError.snapshotUnavailable("No display to read.")
        }
        let config = SCStreamConfiguration()
        config.width = display.width
        config.height = display.height
        config.showsCursor = false
        let own = FrontmostAppTracker.ownBundleID
        let ownApps = content.applications.filter { $0.bundleIdentifier == own }
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let lines = try await recognize(image, displayFrame: display.frame)
        return lines.sorted { lhs, rhs in
            if abs(lhs.rect.minY - rhs.rect.minY) > 4 { return lhs.rect.minY < rhs.rect.minY }
            return lhs.rect.minX < rhs.rect.minX
        }
        #else
        throw ComputerUseError.snapshotUnavailable("ScreenCaptureKit and Vision are unavailable.")
        #endif
    }

    #if canImport(ScreenCaptureKit) && canImport(Vision)
    private static func recognize(_ image: CGImage, displayFrame: CGRect) async throws -> [Line] {
        try await withCheckedThrowingContinuation { continuation in
            let request = VNRecognizeTextRequest { request, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                let observations = (request.results as? [VNRecognizedTextObservation]) ?? []
                let lines: [Line] = observations.compactMap { observation in
                    guard let candidate = observation.topCandidates(1).first, candidate.confidence >= 0.3 else { return nil }
                    // Vision boxes are normalised with a bottom-left origin; convert to global top-left points.
                    let box = observation.boundingBox
                    let rect = CGRect(
                        x: displayFrame.minX + box.minX * displayFrame.width,
                        y: displayFrame.minY + (1 - box.maxY) * displayFrame.height,
                        width: box.width * displayFrame.width,
                        height: box.height * displayFrame.height
                    )
                    return Line(text: candidate.string, rect: rect)
                }
                continuation.resume(returning: lines)
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true

            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            do {
                try handler.perform([request])
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
    #endif
}
