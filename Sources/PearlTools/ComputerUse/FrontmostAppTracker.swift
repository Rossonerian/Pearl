import AppKit
import Foundation

/// Remembers the last app that was not Pearl itself, so computer use keeps observing and acting on the
/// user's app while Pearl's own window (HUD, chat) is frontmost.
final class FrontmostAppTracker: @unchecked Sendable {

    struct App: Sendable, Equatable {
        let pid: pid_t
        let bundleID: String?
        let name: String
    }

    static let shared = FrontmostAppTracker()

    static var ownBundleID: String? { Bundle.main.bundleIdentifier }

    private let lock = NSLock()
    private var lastExternal: App?
    private var token: NSObjectProtocol?

    private init() {
        if let front = NSWorkspace.shared.frontmostApplication {
            record(front)
        }
        token = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.record(app)
        }
    }

    /// The app to observe and act on: the frontmost app, or the last non-Pearl app when Pearl is frontmost.
    func targetApp() -> App? {
        if let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier != Self.ownBundleID {
            record(front)
            return Self.entry(for: front)
        }
        lock.lock()
        defer { lock.unlock() }
        return lastExternal
    }

    func record(_ app: NSRunningApplication) {
        guard app.bundleIdentifier != Self.ownBundleID else { return }
        lock.lock()
        lastExternal = Self.entry(for: app)
        lock.unlock()
    }

    private static func entry(for app: NSRunningApplication) -> App {
        App(
            pid: app.processIdentifier,
            bundleID: app.bundleIdentifier,
            name: app.localizedName ?? app.bundleIdentifier ?? "Unknown app"
        )
    }
}
