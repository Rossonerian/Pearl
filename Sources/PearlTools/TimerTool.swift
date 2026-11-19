import Foundation
import PearlCore
import UserNotifications

/// A countdown timer. `fireDate` is absolute so a restart never resets the countdown.
public struct PearlTimer: Codable, Sendable, Equatable {
    public let id: String
    public let label: String
    public let createdAt: Date
    public let fireDate: Date
    public let durationSeconds: TimeInterval

    public init(id: String = UUID().uuidString, label: String, createdAt: Date, fireDate: Date, durationSeconds: TimeInterval) {
        self.id = id
        self.label = label
        self.createdAt = createdAt
        self.fireDate = fireDate
        self.durationSeconds = durationSeconds
    }
}

/// JSON store for timers at `PearlStoragePaths.supportDirectory/timers.json`. Tests pass their own URL.
public final class TimerStore: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()

    public init(url: URL? = nil) {
        self.url = url ?? PearlStoragePaths.fileURL(named: "timers.json")
    }

    public var fileURL: URL { url }

    public func load() -> [PearlTimer] {
        lock.lock()
        defer { lock.unlock() }
        return Self.read(url)
    }

    @discardableResult
    public func mutate(_ update: (inout [PearlTimer]) -> Void) -> [PearlTimer] {
        lock.lock()
        defer { lock.unlock() }
        var timers = Self.read(url)
        update(&timers)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(timers) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [
                .posixPermissions: 0o700
            ])
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        return timers
    }

    private static func read(_ url: URL) -> [PearlTimer] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([PearlTimer].self, from: data)) ?? []
    }
}

/// Delivers the "timer finished" alert at a given instant. Implementations must be idempotent per `id`.
/// `schedule` returns true when an OS-level alert (or an equivalent background alert) is armed, and false when
/// the alert could not be armed (for example notifications are denied). Callers never wait on it for longer than
/// `TimeoutCap.defaultSeconds`, so an implementation that never completes cannot block a set request.
public protocol TimerNotifying: Sendable {
    func schedule(id: String, label: String, fireDate: Date) async -> Bool
    func cancel(id: String) async
}

/// Used under tests and anywhere alerts must not fire.
public struct NoOpTimerNotifier: TimerNotifying {
    public init() {}
    public func schedule(id: String, label: String, fireDate: Date) async -> Bool { true }
    public func cancel(id: String) async {}
}

/// Runs async work with an upper bound. Returns `fallback` if the work has not finished in time. The work is
/// left running (not cancelled) because it may be a system call that ignores cancellation; its result is dropped.
public enum TimeoutCap {
    public static let defaultSeconds: Double = 3

    public static func run<T: Sendable>(seconds: Double = defaultSeconds, fallback: T, _ work: @escaping @Sendable () async -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            let gate = OnceGate()
            Task {
                let value = await work()
                if gate.claim() { continuation.resume(returning: value) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if gate.claim() { continuation.resume(returning: fallback) }
            }
        }
    }

    private final class OnceGate: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }
}

/// Bundled Pearl uses UserNotifications with an absolute calendar trigger, so re-scheduling after a restart
/// keeps the original finish time. Unbundled processes (CLI) fall back to an in-process wait that posts via osascript.
/// Authorization is requested at most once, in the background; a denied or undetermined permission returns false
/// so the service can fall back to an in-app alert.
public final class SystemTimerNotifier: TimerNotifying, @unchecked Sendable {
    private let lock = NSLock()
    private var inProcess: [String: Task<Void, Never>] = [:]
    private var authorizationTask: Task<Bool, Never>?

    public init() {}

    private var isBundledApp: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension.lowercased() == "app"
    }

    /// One shared request for the process lifetime. Callers await it under `TimeoutCap`, never directly.
    private func notificationsAllowed() -> Task<Bool, Never> {
        lock.lock()
        defer { lock.unlock() }
        if let existing = authorizationTask { return existing }
        let task = Task<Bool, Never> {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                return true
            case .denied:
                return false
            default:
                return (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            }
        }
        authorizationTask = task
        return task
    }

    public func schedule(id: String, label: String, fireDate: Date) async -> Bool {
        let body = label.isEmpty ? "Your timer is done." : "\(label) is done."
        if isBundledApp {
            let allowed = await TimeoutCap.run(fallback: false) { await self.notificationsAllowed().value }
            guard allowed else { return false }
            let content = UNMutableNotificationContent()
            content.title = "Timer finished"
            content.body = body
            content.sound = .default
            // Future timers use an absolute trigger so re-arming after a restart keeps the original finish time.
            // Timers that already elapsed fire one second from now.
            let trigger: UNNotificationTrigger
            if fireDate > Date() {
                let components = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: fireDate)
                trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
            } else {
                trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
            }
            let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
            return await TimeoutCap.run(fallback: false) {
                do {
                    try await UNUserNotificationCenter.current().add(request)
                    return true
                } catch {
                    return false
                }
            }
        }

        let delay = max(0, fireDate.timeIntervalSinceNow)
        let task = Task {
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            Self.postViaOsascript(title: "Timer finished", body: body)
            self.forget(id)
        }
        install(task, for: id)
        return true
    }

    public func cancel(id: String) async {
        if isBundledApp {
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
        }
        removeTask(for: id)?.cancel()
    }

    private func install(_ task: Task<Void, Never>, for id: String) {
        lock.lock()
        defer { lock.unlock() }
        inProcess[id]?.cancel()
        inProcess[id] = task
    }

    private func removeTask(for id: String) -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        return inProcess.removeValue(forKey: id)
    }

    private func forget(_ id: String) {
        _ = removeTask(for: id)
    }

    private static func postViaOsascript(title: String, body: String) {
        let script = "display notification \(AppleScriptEscaper.quote(body)) with title \(AppleScriptEscaper.quote(title))"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        try? process.run()
    }
}

public enum TimerServiceError: Error, Equatable {
    case outOfRange
}

/// Owns timer state: starts, lists, cancels, and re-arms pending timers after a restart.
///
/// Setting a timer never waits on the OS. Each timer gets a background delivery task that asks the notifier to arm
/// an OS alert (capped at `TimeoutCap.defaultSeconds`). If the alert was not armed, the delivery task sleeps until
/// the finish time and calls `onFallbackAlert` (the HUD and a sound in the app).
public final class TimerService: @unchecked Sendable {
    public static let shared = TimerService(
        store: TimerStore(),
        notifier: PearlStoragePaths.isRunningTests ? NoOpTimerNotifier() : SystemTimerNotifier()
    )

    public static let maxDuration: TimeInterval = 24 * 3600
    public static let maxLabelLength = 60

    public let store: TimerStore
    public let notifier: TimerNotifying
    private let clock: @Sendable () -> Date
    private let lock = NSLock()
    private var resumed = false
    private var deliveries: [String: Task<Void, Never>] = [:]
    /// Called on the background executor when a timer finishes without an OS alert. Set once at launch.
    public var onFallbackAlert: (@Sendable (PearlTimer) -> Void)?

    public init(store: TimerStore, notifier: TimerNotifying, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.notifier = notifier
        self.clock = clock
    }

    public func start(seconds: TimeInterval, label: String) async throws -> PearlTimer {
        guard seconds >= 1, seconds <= Self.maxDuration else {
            throw TimerServiceError.outOfRange
        }
        let now = clock()
        let timer = PearlTimer(
            label: String(label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxLabelLength)),
            createdAt: now,
            fireDate: now.addingTimeInterval(seconds),
            durationSeconds: seconds
        )
        store.mutate { $0.append(timer) }
        deliver(timer)
        return timer
    }

    /// Timers that have not fired yet, soonest first.
    public func active() -> [PearlTimer] {
        let now = clock()
        return store.load().filter { $0.fireDate > now }.sorted { $0.fireDate < $1.fireDate }
    }

    public func remainingSeconds(of timer: PearlTimer) -> TimeInterval {
        max(0, timer.fireDate.timeIntervalSince(clock()))
    }

    public func cancel(id: String) async {
        store.mutate { $0.removeAll { $0.id == id } }
        takeDelivery(id)?.cancel()
        await notifier.cancel(id: id)
    }

    /// Re-arms timers after a restart. Timers that elapsed while Pearl was closed alert now. Returns immediately;
    /// the arming runs in the background.
    public func resumeIfNeeded() async {
        let shouldResume: Bool = lock.withLock {
            if resumed { return false }
            resumed = true
            return true
        }
        guard shouldResume else { return }
        for timer in store.load() {
            deliver(timer)
        }
    }

    /// Starts the background delivery for one timer. Never blocks the caller.
    private func deliver(_ timer: PearlTimer) {
        let task = Task { [weak self] in
            guard let self else { return }
            let armed = await TimeoutCap.run(fallback: false) {
                await self.notifier.schedule(id: timer.id, label: timer.label, fireDate: timer.fireDate)
            }
            let delay = timer.fireDate.timeIntervalSince(self.clock())
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            if !armed {
                self.onFallbackAlert?(timer)
            }
            self.store.mutate { $0.removeAll { $0.id == timer.id } }
            _ = self.takeDelivery(timer.id)
        }
        replaceDelivery(timer.id, with: task)
    }

    private func takeDelivery(_ id: String) -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        return deliveries.removeValue(forKey: id)
    }

    private func replaceDelivery(_ id: String, with task: Task<Void, Never>) {
        lock.lock()
        defer { lock.unlock() }
        deliveries[id]?.cancel()
        deliveries[id] = task
    }
}

/// `timer` tool: set, list (with time left), or cancel countdown timers. Durations accept "1 minute",
/// "90 seconds", "1h 30m", or a number of seconds from the router.
public final class TimerTool: PearlTool {
    public let name = "timer"
    public let description = "Set, list, or cancel countdown timers that notify you when they finish"
    public let tier = ToolTier.t1Reversible
    public let requiredTCC: [TCCService] = []
    public let isReversible = true

    public var argumentDescriptors: [ToolArgumentDescriptor] {
        [
            ToolArgumentDescriptor(name: "action", type: "string", description: "set, list, or cancel (default: set when a duration is given, otherwise list)", isRequired: false, allowedValues: ["set", "list", "cancel"]),
            ToolArgumentDescriptor(name: "duration", type: "string", description: "Duration such as '1 minute', '90 seconds', '1h 30m', or seconds", isRequired: false),
            ToolArgumentDescriptor(name: "label", type: "string", description: "Optional name for the timer, such as 'pasta'", isRequired: false),
            ToolArgumentDescriptor(name: "all", type: "string", description: "Pass 'true' with cancel to cancel every timer", isRequired: false)
        ]
    }

    private let service: TimerService

    public init(service: TimerService = .shared) {
        self.service = service
    }

    public func execute(args: [String: String], context: ToolExecutionContext) async throws -> ToolResult {
        await service.resumeIfNeeded()
        let rawDuration = (args["duration"] ?? args["time"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let action = (args["action"] ?? (rawDuration.isEmpty ? "list" : "set")).lowercased()
        let label = (args["label"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        switch action {
        case "set", "start", "create", "new":
            guard let seconds = Self.parseSeconds(rawDuration) else {
                return ToolResult(
                    success: false,
                    message: "How long should the timer be? For example, '1 minute' or '90 seconds'.",
                    errorCode: .invalidArguments
                )
            }
            guard seconds >= 1, seconds <= TimerService.maxDuration else {
                return ToolResult(success: false, message: "Timers can run from 1 second to 24 hours.", errorCode: .invalidArguments)
            }
            let timer: PearlTimer
            do {
                timer = try await service.start(seconds: seconds, label: label)
            } catch {
                return ToolResult(success: false, message: "Timers can run from 1 second to 24 hours.", errorCode: .invalidArguments)
            }
            let finish = Self.clockString(timer.fireDate)
            let named = timer.label.isEmpty ? "" : " for \(timer.label)"
            let service = self.service
            let timerID = timer.id
            return ToolResult(
                success: true,
                message: "Timer set\(named) for \(DurationPhrase.describe(seconds: seconds)). It will go off at \(finish).",
                undoAction: { await service.cancel(id: timerID) },
                errorCode: .completed
            )

        case "list", "status", "show", "check", "get":
            let timers = service.active()
            guard !timers.isEmpty else {
                return ToolResult(success: true, message: "You have no timers running.", errorCode: .completed)
            }
            let lines = timers.map { timer -> String in
                let name = timer.label.isEmpty ? "Timer" : "'\(timer.label)'"
                let left = DurationPhrase.describe(seconds: service.remainingSeconds(of: timer))
                return "\(name) has \(left) left"
            }
            return ToolResult(
                success: true,
                message: "You have \(timers.count) timer\(timers.count == 1 ? "" : "s"): " + lines.joined(separator: "; ") + ".",
                errorCode: .completed
            )

        case "cancel", "stop", "delete", "clear", "remove":
            let timers = service.active()
            guard !timers.isEmpty else {
                return ToolResult(success: true, message: "You have no timers running.", errorCode: .completed)
            }
            if args["all"]?.lowercased() == "true" {
                for timer in timers { await service.cancel(id: timer.id) }
                return ToolResult(success: true, message: "Cancelled \(timers.count) timer\(timers.count == 1 ? "" : "s").", errorCode: .completed)
            }
            if !label.isEmpty {
                let matches = timers.filter { $0.label.localizedCaseInsensitiveContains(label) }
                guard let match = matches.first else {
                    return ToolResult(success: false, message: "No timer matching '\(label)' is running.", errorCode: .invalidArguments)
                }
                await service.cancel(id: match.id)
                return ToolResult(success: true, message: "Cancelled the timer\(match.label.isEmpty ? "" : " for \(match.label)").", errorCode: .completed)
            }
            if timers.count == 1, let only = timers.first {
                await service.cancel(id: only.id)
                return ToolResult(success: true, message: "Cancelled the timer\(only.label.isEmpty ? "" : " for \(only.label)").", errorCode: .completed)
            }
            let names = timers.map { $0.label.isEmpty ? "untitled timer" : "'\($0.label)'" }
            return ToolResult(
                success: true,
                message: "You have \(timers.count) timers: \(names.joined(separator: ", ")). Which one should I cancel?",
                errorCode: .completed
            )

        default:
            return ToolResult(success: false, message: "Unsupported timer action '\(action)'. Use set, list, or cancel.", errorCode: .invalidArguments)
        }
    }

    /// Accepts a plain number of seconds or a spoken duration. Returns nil when nothing usable was given.
    public static func parseSeconds(_ raw: String) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let number = Double(trimmed) { return number }
        return DurationPhrase.parse(trimmed)
    }

    private static func clockString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter.string(from: date)
    }
}
