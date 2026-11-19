import Foundation

/// Watches system memory pressure and tells registered subsystems (MLX model, neural TTS, ...) when to unload.
///
/// This type is only the mechanism: it publishes `currentPressure` and calls handlers. Subsystems decide what to
/// release. Handlers run on a background queue, so they must be thread-safe and must not block.
public final class MemoryGovernor: @unchecked Sendable {
    public enum Pressure: Int, Sendable, Comparable {
        case normal = 0
        case warning = 1
        case critical = 2

        public static func < (lhs: Pressure, rhs: Pressure) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public typealias Handler = @Sendable (Pressure) -> Void

    public static let shared = MemoryGovernor()

    private let lock = NSLock()
    private var pressure: Pressure = .normal
    private var handlers: [UUID: Handler] = [:]
    private var source: DispatchSourceMemoryPressure?

    /// The most recent pressure level delivered.
    public var currentPressure: Pressure {
        lock.lock()
        defer { lock.unlock() }
        return pressure
    }

    /// - Parameter monitorSystemPressure: when false, no system source is created and only `deliver(_:)` publishes levels.
    public init(monitorSystemPressure: Bool = true) {
        if monitorSystemPressure {
            startMonitoring()
        }
    }

    deinit {
        source?.cancel()
    }

    private func startMonitoring() {
        let queue = DispatchQueue(label: "ai.pearl.memory-pressure", qos: .utility)
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: queue)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            let event = source.data
            if event.contains(.critical) {
                self.deliver(.critical)
            } else if event.contains(.warning) {
                self.deliver(.warning)
            } else {
                self.deliver(.normal)
            }
        }
        lock.lock()
        self.source = source
        lock.unlock()
        source.resume()
    }

    /// Registers a handler for every pressure event. Returns an id for `removeHandler(_:)`.
    @discardableResult
    public func onPressure(_ handler: @escaping Handler) -> UUID {
        let id = UUID()
        lock.lock()
        handlers[id] = handler
        lock.unlock()
        return id
    }

    public func removeHandler(_ id: UUID) {
        lock.lock()
        handlers.removeValue(forKey: id)
        lock.unlock()
    }

    /// Publishes a pressure level and notifies every handler. Called by the system source; also usable directly.
    public func deliver(_ level: Pressure) {
        lock.lock()
        pressure = level
        let current = Array(handlers.values)
        lock.unlock()
        for handler in current {
            handler(level)
        }
    }
}
