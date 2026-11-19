import XCTest
@testable import PearlCore

private final class PressureLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Int] = []

    func append(_ value: Int) {
        lock.lock()
        defer { lock.unlock() }
        stored.append(value)
    }

    var values: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

final class AgentMemoryGovernorTests: XCTestCase {
    func testDeliverPublishesPressureAndNotifiesHandlers() {
        let governor = MemoryGovernor(monitorSystemPressure: false)
        XCTAssertEqual(governor.currentPressure, .normal)

        let received = PressureLog()
        let id = governor.onPressure { level in received.append(level.rawValue) }

        governor.deliver(.warning)
        governor.deliver(.critical)
        governor.deliver(.normal)

        XCTAssertEqual(governor.currentPressure, .normal)
        XCTAssertEqual(received.values, [1, 2, 0])

        governor.removeHandler(id)
        governor.deliver(.critical)
        XCTAssertEqual(received.values.count, 3, "removed handlers are not called")
    }

    func testPressureOrdering() {
        XCTAssertLessThan(MemoryGovernor.Pressure.normal, .warning)
        XCTAssertLessThan(MemoryGovernor.Pressure.warning, .critical)
    }
}
