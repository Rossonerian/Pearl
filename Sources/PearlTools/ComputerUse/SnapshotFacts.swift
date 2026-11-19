import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import PearlCore
import Foundation

/// Per-element facts captured with a snapshot. They are not part of the model-facing `UIElementRef`,
/// so they live beside the snapshot in `SnapshotRegistry` and are read by the classifier and executor.
public struct ElementFacts: Sendable, Equatable {
    public var inDialog: Bool          // inside an AXSheet, AXDialog or system dialog
    public var isFocused: Bool         // had keyboard focus when observed
    public var rawRole: String         // AX role at observation time ("" for OCR)
    public var rawSubrole: String      // AX subrole at observation time

    public init(inDialog: Bool = false, isFocused: Bool = false, rawRole: String = "", rawSubrole: String = "") {
        self.inDialog = inDialog
        self.isFocused = isFocused
        self.rawRole = rawRole
        self.rawSubrole = rawSubrole
    }
}

/// Window-level facts captured with a snapshot.
public struct SnapshotFacts: Sendable, Equatable {
    public var windowTitle: String?
    public var windowIdentifier: String?   // AXIdentifier of the window, used to recognise System Settings panes
    public var windowFrame: CGRectCodable?
    public var elements: [Int: ElementFacts]

    public init(windowTitle: String? = nil, windowIdentifier: String? = nil, windowFrame: CGRectCodable? = nil, elements: [Int: ElementFacts] = [:]) {
        self.windowTitle = windowTitle
        self.windowIdentifier = windowIdentifier
        self.windowFrame = windowFrame
        self.elements = elements
    }
}

/// Live state of the desktop, read immediately before input is sent. Abstracted so tests can fake it.
public struct LiveApp: Sendable, Equatable {
    public let bundleID: String?
    public let pid: pid_t
    public let name: String
    public init(bundleID: String?, pid: pid_t, name: String) {
        self.bundleID = bundleID; self.pid = pid; self.name = name
    }
}

public struct LiveWindow: Sendable, Equatable {
    public let title: String?
    public let identifier: String?
    public let frame: CGRectCodable?
    public init(title: String?, identifier: String?, frame: CGRectCodable?) {
        self.title = title; self.identifier = identifier; self.frame = frame
    }
}

/// A live accessibility element, re-read from the system. `node` is nil when the state is synthetic.
public struct LiveElementState: @unchecked Sendable {
    public let node: AXUIElement?
    public let role: String
    public let subrole: String
    public let label: String
    public let enabled: Bool
    public let frame: CGRect?
    public init(node: AXUIElement?, role: String, subrole: String, label: String, enabled: Bool, frame: CGRect?) {
        self.node = node; self.role = role; self.subrole = subrole; self.label = label; self.enabled = enabled; self.frame = frame
    }
}

/// Reads and drives the live desktop. The production implementation uses NSWorkspace and the AX API.
protocol LiveDesktop: Sendable {
    func isAccessibilityTrusted() -> Bool
    func frontmostApp() -> LiveApp?
    /// Brings the first running app with this bundle identifier to the front. Does not wait.
    func activate(bundleID: String)
    func frontWindow(pid: pid_t) -> LiveWindow?
    func focusedElement(pid: pid_t) -> LiveElementState?
    func state(of node: AXUIElement) -> LiveElementState
}

/// Production live desktop.
struct SystemLiveDesktop: LiveDesktop {
    func isAccessibilityTrusted() -> Bool { AXIsProcessTrusted() }

    func frontmostApp() -> LiveApp? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return LiveApp(bundleID: app.bundleIdentifier, pid: app.processIdentifier, name: app.localizedName ?? app.bundleIdentifier ?? "")
    }

    func activate(bundleID: String) {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.activate()
    }

    func frontWindow(pid: pid_t) -> LiveWindow? {
        let app = AXUIElementCreateApplication(pid)
        guard let window = AXTreeWalker.element(app, "AXFocusedWindow") ?? AXTreeWalker.element(app, "AXMainWindow") else {
            return nil
        }
        let frame = AXTreeWalker.frame(window).map { CGRectCodable(x: $0.minX, y: $0.minY, width: $0.width, height: $0.height) }
        return LiveWindow(
            title: LabelNormalizer.clean(AXTreeWalker.string(window, "AXTitle")).nilIfEmptyString,
            identifier: AXTreeWalker.string(window, "AXIdentifier"),
            frame: frame
        )
    }

    func focusedElement(pid: pid_t) -> LiveElementState? {
        let app = AXUIElementCreateApplication(pid)
        guard let node = AXTreeWalker.element(app, "AXFocusedUIElement") else { return nil }
        return state(of: node)
    }

    func state(of node: AXUIElement) -> LiveElementState {
        LiveElementState(
            node: node,
            role: AXTreeWalker.string(node, "AXRole") ?? "",
            subrole: AXTreeWalker.string(node, "AXSubrole") ?? "",
            label: AXTreeWalker.label(node),
            enabled: AXTreeWalker.bool(node, "AXEnabled") ?? true,
            frame: AXTreeWalker.frame(node)
        )
    }
}

private extension String {
    var nilIfEmptyString: String? { isEmpty ? nil : self }
}
