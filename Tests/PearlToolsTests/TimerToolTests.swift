import XCTest
@testable import PearlCore
@testable import PearlTools

/// Timer parsing, persistence and tool behaviour. Every store is a temp file and every notifier is a fake,
/// so no real timer or notification is ever created.
final class TimerToolTests: XCTestCase {

    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("TimerToolTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private var storeURL: URL { directory.appendingPathComponent("timers.json") }

    private func makeService(clock: ClockBox, notifier: RecordingNotifier = RecordingNotifier()) -> TimerService {
        TimerService(store: TimerStore(url: storeURL), notifier: notifier, clock: { clock.now })
    }

    private let context = ToolExecutionContext(trustState: .trusted)

    // MARK: - Parsing

    func testParseSecondsAcceptsNumbersAndSpokenDurations() {
        XCTAssertEqual(TimerTool.parseSeconds("90"), 90)
        XCTAssertEqual(TimerTool.parseSeconds("1 minute"), 60)
        XCTAssertEqual(TimerTool.parseSeconds("1h 30m"), 5400)
        XCTAssertNil(TimerTool.parseSeconds(""))
        XCTAssertNil(TimerTool.parseSeconds("soon"))
    }

    // MARK: - Service and persistence

    func testStartedTimerIsPersistedAndCountsDown() async throws {
        let clock = ClockBox(Date(timeIntervalSince1970: 1_800_000_000))
        let service = makeService(clock: clock)
        let timer = try await service.start(seconds: 60, label: "  pasta  ")

        XCTAssertEqual(timer.label, "pasta")
        XCTAssertEqual(service.active().map(\.id), [timer.id])
        XCTAssertEqual(service.remainingSeconds(of: timer), 60, accuracy: 0.001)

        clock.now = clock.now.addingTimeInterval(45)
        XCTAssertEqual(service.remainingSeconds(of: timer), 15, accuracy: 0.001)
        XCTAssertTrue(FileManager.default.fileExists(atPath: storeURL.path))
    }

    func testTimersSurviveRestartWithTheSameFinishTime() async throws {
        let clock = ClockBox(Date(timeIntervalSince1970: 1_800_000_000))
        let first = makeService(clock: clock)
        let timer = try await first.start(seconds: 600, label: "tea")

        // A second service over the same file stands in for a restart.
        let notifier = RecordingNotifier()
        let restarted = makeService(clock: clock, notifier: notifier)
        clock.now = clock.now.addingTimeInterval(120)
        await restarted.resumeIfNeeded()

        let restored = restarted.active()
        XCTAssertEqual(restored.count, 1)
        XCTAssertEqual(restored.first?.label, "tea")
        XCTAssertEqual(restored.first?.fireDate, timer.fireDate, "A restart must not move the finish time")
        await waitUntil { notifier.scheduledIDs() == [timer.id] }
        XCTAssertEqual(notifier.scheduledIDs(), [timer.id])
        XCTAssertEqual(notifier.scheduledDate(for: timer.id), timer.fireDate)
    }

    func testOverdueTimersAreAlertedOnResumeAndRemoved() async throws {
        let clock = ClockBox(Date(timeIntervalSince1970: 1_800_000_000))
        let first = makeService(clock: clock)
        _ = try await first.start(seconds: 30, label: "eggs")

        clock.now = clock.now.addingTimeInterval(120)
        let notifier = RecordingNotifier()
        let restarted = makeService(clock: clock, notifier: notifier)
        await restarted.resumeIfNeeded()

        await waitUntil { notifier.scheduledIDs().count == 1 && restarted.store.load().isEmpty }
        XCTAssertEqual(notifier.scheduledIDs().count, 1, "The elapsed timer is still alerted once")
        XCTAssertTrue(restarted.store.load().isEmpty, "Elapsed timers are removed from the store")
        XCTAssertTrue(restarted.active().isEmpty)
    }

    func testResumeRunsOnlyOnce() async throws {
        let clock = ClockBox(Date(timeIntervalSince1970: 1_800_000_000))
        let service = makeService(clock: clock)
        _ = try await service.start(seconds: 300, label: "")
        let notifier = RecordingNotifier()
        let counting = TimerService(store: TimerStore(url: storeURL), notifier: notifier, clock: { clock.now })
        await counting.resumeIfNeeded()
        await counting.resumeIfNeeded()
        await waitUntil { notifier.scheduledIDs().count >= 1 }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(notifier.scheduledIDs().count, 1)
    }

    func testCancelRemovesTimerAndCancelsAlert() async throws {
        let clock = ClockBox(Date(timeIntervalSince1970: 1_800_000_000))
        let notifier = RecordingNotifier()
        let service = makeService(clock: clock, notifier: notifier)
        let timer = try await service.start(seconds: 60, label: "")
        await service.cancel(id: timer.id)

        XCTAssertTrue(service.active().isEmpty)
        XCTAssertEqual(notifier.cancelledIDs(), [timer.id])
    }

    func testOutOfRangeDurationsAreRejected() async {
        let service = makeService(clock: ClockBox(Date()))
        do {
            _ = try await service.start(seconds: 0, label: "")
            XCTFail("Zero seconds must be rejected")
        } catch {
            XCTAssertEqual(error as? TimerServiceError, .outOfRange)
        }
        do {
            _ = try await service.start(seconds: TimerService.maxDuration + 1, label: "")
            XCTFail("More than 24 hours must be rejected")
        } catch {
            XCTAssertEqual(error as? TimerServiceError, .outOfRange)
        }
    }

    // MARK: - Tool

    func testSetListAndCancelThroughTheTool() async throws {
        let clock = ClockBox(Date(timeIntervalSince1970: 1_800_000_000))
        let service = makeService(clock: clock)
        let tool = TimerTool(service: service)

        let set = try await tool.execute(args: ["action": "set", "duration": "1 minute", "label": "pasta"], context: context)
        XCTAssertTrue(set.success)
        XCTAssertTrue(set.message.contains("1 minute"), set.message)
        XCTAssertTrue(set.message.contains("pasta"), set.message)
        XCTAssertNotNil(set.undoAction, "Setting a timer is reversible")

        clock.now = clock.now.addingTimeInterval(20)
        let list = try await tool.execute(args: ["action": "list"], context: context)
        XCTAssertTrue(list.message.contains("'pasta' has 40 seconds left"), list.message)

        let cancel = try await tool.execute(args: ["action": "cancel", "label": "pasta"], context: context)
        XCTAssertTrue(cancel.success)
        XCTAssertTrue(service.active().isEmpty)
    }

    func testSetWithoutDurationAsksHowLong() async throws {
        let tool = TimerTool(service: makeService(clock: ClockBox(Date())))
        let result = try await tool.execute(args: ["action": "set"], context: context)
        XCTAssertFalse(result.success)
        XCTAssertTrue(result.message.contains("How long"))
    }

    func testCancelWithSeveralTimersAsksWhichOne() async throws {
        let clock = ClockBox(Date(timeIntervalSince1970: 1_800_000_000))
        let service = makeService(clock: clock)
        let tool = TimerTool(service: service)
        _ = try await tool.execute(args: ["duration": "60", "label": "tea"], context: context)
        _ = try await tool.execute(args: ["duration": "120", "label": "eggs"], context: context)

        let ambiguous = try await tool.execute(args: ["action": "cancel"], context: context)
        XCTAssertTrue(ambiguous.message.contains("Which one"), ambiguous.message)
        XCTAssertEqual(service.active().count, 2, "Nothing is cancelled without a choice")

        let all = try await tool.execute(args: ["action": "cancel", "all": "true"], context: context)
        XCTAssertTrue(all.message.contains("Cancelled 2 timers"), all.message)
        XCTAssertTrue(service.active().isEmpty)
    }

    func testListWithNoTimers() async throws {
        let tool = TimerTool(service: makeService(clock: ClockBox(Date())))
        let result = try await tool.execute(args: ["action": "list"], context: context)
        XCTAssertEqual(result.message, "You have no timers running.")
    }

    func testUndoCancelsTheTimer() async throws {
        let service = makeService(clock: ClockBox(Date()))
        let tool = TimerTool(service: service)
        let result = try await tool.execute(args: ["duration": "300"], context: context)
        XCTAssertEqual(service.active().count, 1)
        try await result.undoAction?()
        XCTAssertTrue(service.active().isEmpty)
    }

    func testTimerToolIsReversibleAndNotIrreversible() {
        let tool = TimerTool(service: makeService(clock: ClockBox(Date())))
        XCTAssertTrue(tool.isReversible)
        XCTAssertEqual(tool.name, "timer")
    }
}

/// Polls until `condition` holds or about two seconds pass. Used where delivery runs in the background.
func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<200 where !condition() {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}

/// A notifier whose schedule never returns, the way a system permission prompt can hang.
final class HangingNotifier: TimerNotifying, @unchecked Sendable {
    func schedule(id: String, label: String, fireDate: Date) async -> Bool {
        await withCheckedContinuation { (_: CheckedContinuation<Bool, Never>) in }
    }

    func cancel(id: String) async {}
}

/// Mutable clock for deterministic countdowns.
final class ClockBox: @unchecked Sendable {
    var now: Date
    init(_ now: Date) { self.now = now }
}

/// Records scheduling calls instead of posting notifications.
final class RecordingNotifier: TimerNotifying, @unchecked Sendable {
    private let lock = NSLock()
    private var scheduled: [(id: String, fireDate: Date)] = []
    private var cancelled: [String] = []

    var armed = true

    func schedule(id: String, label: String, fireDate: Date) async -> Bool {
        record(scheduled: (id, fireDate))
        return armed
    }

    func cancel(id: String) async {
        record(cancelled: id)
    }

    func scheduledIDs() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return scheduled.map(\.id)
    }

    func scheduledDate(for id: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return scheduled.last(where: { $0.id == id })?.fireDate
    }

    func cancelledIDs() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    private func record(scheduled entry: (String, Date)? = nil, cancelled id: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let entry { scheduled.append((id: entry.0, fireDate: entry.1)) }
        if let id { cancelled.append(id) }
    }
}

final class TimerNonBlockingTests: XCTestCase {

    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("TimerNonBlocking-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func makeService(notifier: TimerNotifying) -> TimerService {
        TimerService(store: TimerStore(url: directory.appendingPathComponent("timers.json")), notifier: notifier)
    }

    func testSetReturnsQuicklyWhenNotifierNeverCompletes() async throws {
        let service = makeService(notifier: HangingNotifier())
        let tool = TimerTool(service: service)
        let started = Date()
        let result = try await tool.execute(args: ["duration": "1 minute", "label": "pasta"], context: ToolExecutionContext(trustState: .trusted))
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertTrue(result.success)
        XCTAssertLessThan(elapsed, 1.0, "Setting a timer must not wait on the OS notifier")
        XCTAssertEqual(service.active().count, 1, "The in-app timer exists immediately")
    }

    func testFallbackAlertFiresWhenNotificationIsNotArmed() async throws {
        let notifier = RecordingNotifier()
        notifier.armed = false
        let service = makeService(notifier: notifier)
        let fired = FiredBox()
        service.onFallbackAlert = { timer in fired.add(timer.id) }

        let timer = try await service.start(seconds: 1, label: "tea")
        await waitUntil { fired.ids().isEmpty == false }
        XCTAssertEqual(fired.ids(), [timer.id])
        XCTAssertTrue(service.active().isEmpty, "A delivered timer is removed")
    }

    func testNoFallbackAlertWhenOSAlertIsArmed() async throws {
        let notifier = RecordingNotifier()
        let service = makeService(notifier: notifier)
        let fired = FiredBox()
        service.onFallbackAlert = { timer in fired.add(timer.id) }

        _ = try await service.start(seconds: 1, label: "tea")
        await waitUntil { notifier.scheduledIDs().count == 1 }
        try await Task.sleep(nanoseconds: 1_300_000_000)
        XCTAssertTrue(fired.ids().isEmpty, "The OS alert covers the timer, so the HUD fallback stays silent")
    }

    func testCancelStopsTheFallbackAlert() async throws {
        let notifier = RecordingNotifier()
        notifier.armed = false
        let service = makeService(notifier: notifier)
        let fired = FiredBox()
        service.onFallbackAlert = { timer in fired.add(timer.id) }

        let timer = try await service.start(seconds: 1, label: "")
        await service.cancel(id: timer.id)
        try await Task.sleep(nanoseconds: 1_300_000_000)
        XCTAssertTrue(fired.ids().isEmpty)
    }
}

final class FiredBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func add(_ id: String) { lock.lock(); values.append(id); lock.unlock() }
    func ids() -> [String] { lock.lock(); defer { lock.unlock() }; return values }
}

