import XCTest
@testable import PearlCore

/// Simulates a tool such as Vision OCR that does not honour cancellation.
private final class UncancellableScreenTool: PearlTool {
    let name = "read_screen_text"
    let description = "Test double for a non-cancellable screen read"
    let tier = ToolTier.t0Observe
    let requiredTCC: [TCCService] = []
    let isReversible = false

    func execute(args: [String: String], context: ToolExecutionContext) async throws -> ToolResult {
        Thread.sleep(forTimeInterval: 12)
        return ToolResult(success: true, message: "late result")
    }
}

final class ModelToolExecutorTimeoutTests: XCTestCase {

    func testTimeoutReturnsAtCatalogDeadlineEvenWhenToolIgnoresCancellation() async {
        let registry = ToolRegistry()
        registry.register(UncancellableScreenTool())
        let executor = ModelToolExecutor(registry: registry)

        let start = ContinuousClock.now
        let summary = await executor.executeToolCalls(
            [ModelToolCall(toolName: "read_screen_text", arguments: [:])],
            providerIsLocal: false,
            context: ToolExecutionContext()
        )
        let elapsed = start.duration(to: .now)

        // Catalog deadline for read_screen_text is 8 s; the tool would take 12 s.
        XCTAssertLessThan(elapsed, .seconds(11), "Turn must not wait for a tool that ignores cancellation")
        XCTAssertEqual(summary.toolCallsSucceeded, 0)
        XCTAssertEqual(summary.results.first?.success, false)
        XCTAssertTrue(summary.synthesizedMessage.contains("'read_screen_text'"), "Timeout must name the real tool")
        XCTAssertTrue(summary.synthesizedMessage.contains("timed out"))
        XCTAssertFalse(summary.synthesizedMessage.contains("'operation'"))
    }
}
