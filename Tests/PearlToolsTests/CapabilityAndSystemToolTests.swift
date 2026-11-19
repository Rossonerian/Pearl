import XCTest
@testable import PearlCore
@testable import PearlTools

/// Capability answer (derived from the registered catalog), disk and system facts, and catalog risk labels.
final class CapabilityAndSystemToolTests: XCTestCase {

    /// A private catalog populated the same way the app does, so nothing touches the shared instance.
    private func populatedCatalog() -> CentralToolCatalog {
        let catalog = CentralToolCatalog()
        PearlToolsRegistry.registerAll(into: ToolRegistry(), catalog: catalog)
        return catalog
    }

    // MARK: - Capability answer

    func testCapabilityAnswerIsNonEmptyAndListsRegisteredCategories() {
        let names = Set(populatedCatalog().allToolNames())
        let answer = CapabilityAnswer.build(availableTools: names, skillCount: 3, skillExamples: ["start my workday"])

        XCTAssertFalse(answer.isEmpty)
        XCTAssertTrue(answer.contains("- Timers: \"set a timer for 10 minutes\""), answer)
        XCTAssertTrue(answer.contains("- Reminders and calendar:"), answer)
        XCTAssertTrue(answer.contains("- Saved skills: 3"), answer)
        XCTAssertTrue(answer.contains("\"start my workday\""), answer)
    }

    func testCapabilityAnswerOnlyMentionsToolsThatExist() {
        let names = Set(populatedCatalog().allToolNames()).subtracting(["timer"])
        let answer = CapabilityAnswer.build(availableTools: names)

        XCTAssertFalse(answer.contains("- Timers:"), "A category without a registered tool must not be advertised")
        XCTAssertTrue(answer.contains("- Mac status:"), answer)
    }

    func testCapabilityAnswerWithNoToolsKeepsBuiltInsAndStillSaysSomething() {
        let answer = CapabilityAnswer.build(availableTools: [], skillCount: 0)
        XCTAssertFalse(answer.isEmpty)
        XCTAssertTrue(answer.contains("- Time:"), "Built-in intents do not depend on the tool registry: \(answer)")
        XCTAssertFalse(answer.contains("- Timers:"), answer)
    }

    func testEveryCapabilityExampleNamesAToolOrBuiltIn() {
        let names = Set(populatedCatalog().allToolNames())
        for category in CapabilityAnswer.categories {
            for example in category.examples {
                let known = names.contains(example.tool) || CapabilityAnswer.builtInIntents.contains(example.tool)
                XCTAssertTrue(known, "Example '\(example.phrase)' points at unregistered tool '\(example.tool)'")
            }
        }
    }

    func testPearlCapabilitiesToolReturnsAnAnswer() async throws {
        _ = populatedCatalog()
        let tool = PearlCapabilitiesTool()
        let result = try await tool.execute(args: [:], context: ToolExecutionContext(trustState: .trusted))
        XCTAssertTrue(result.success)
        XCTAssertFalse(result.message.isEmpty)
    }

    // MARK: - Disk and system facts

    func testDiskMessageFormatsFreeAndTotal() {
        let message = DiskSpaceReport.message(freeBytes: 250_000_000_000, totalBytes: 500_000_000_000, volumeName: "Macintosh HD")
        XCTAssertTrue(message.hasPrefix("Macintosh HD has "), message)
        XCTAssertTrue(message.contains("(50% used)"), message)
    }

    func testDiskMessageHandlesMissingVolumeName() {
        let message = DiskSpaceReport.message(freeBytes: 1, totalBytes: 2, volumeName: nil)
        XCTAssertTrue(message.hasPrefix("your startup disk"), message)
    }

    func testDiskSpaceToolReadsTheStartupVolume() async throws {
        let result = try await DiskSpaceTool().execute(args: [:], context: ToolExecutionContext(trustState: .trusted))
        XCTAssertTrue(result.success)
        XCTAssertTrue(result.message.contains("free of"), result.message)
    }

    func testUptimeAndMemoryDescriptions() {
        XCTAssertEqual(SystemFacts.uptimeDescription(seconds: 93_784), "1 day 2 hours 3 minutes")
        XCTAssertEqual(SystemFacts.uptimeDescription(seconds: 59), "0 minutes")
        XCTAssertEqual(SystemFacts.memoryDescription(bytes: 17_179_869_184), "16 GB")
    }

    func testSystemSummaryNamesChipMemoryAndVersion() {
        let summary = SystemFacts.summary(
            chip: "Apple M3 Pro",
            memoryBytes: 36_507_222_016,
            cores: 12,
            os: "macOS 26.0",
            uptimeSeconds: 7200
        )
        XCTAssertTrue(summary.contains("macOS 26.0"), summary)
        XCTAssertTrue(summary.contains("Apple M3 Pro"), summary)
        XCTAssertTrue(summary.contains("34 GB"), summary)
    }

    func testSystemInfoToolReturnsFacts() async throws {
        let result = try await SystemInfoTool().execute(args: [:], context: ToolExecutionContext(trustState: .trusted))
        XCTAssertTrue(result.success)
        XCTAssertTrue(result.message.contains("memory"), result.message)
    }

    // MARK: - Catalog risk labels

    func testReadOnlyToolsAreNeverLabelledIrreversible() {
        let catalog = populatedCatalog()
        let notificationTools: Set<String> = ["post_notification", "notification"]
        let readOnly = catalog.allMetadata().filter { $0.tier == .t0Observe && !notificationTools.contains($0.name) }

        XCTAssertFalse(readOnly.isEmpty)
        for meta in readOnly {
            XCTAssertTrue(meta.isReversible, "Read-only tool '\(meta.name)' must not be labelled irreversible")
        }
    }

    func testNamedReadOnlyToolsAreLabelledCorrectly() {
        let catalog = populatedCatalog()
        for name in ["battery", "volume", "disk_space", "system_info", "list_calendar_events", "list_directory", "read_clipboard", "read_screen_text", "pearl_capabilities", "weather", "list_windows", "frontmost_app"] {
            let tool = catalog.tool(named: name)
            XCTAssertNotNil(tool, "\(name) should be registered")
            if let meta = catalog.metadata(for: name), meta.tier == .t0Observe {
                XCTAssertTrue(meta.isReversible, "\(name)")
            }
        }
        XCTAssertEqual(catalog.metadata(for: "battery")?.tier, .t0Observe)
    }

    func testReminderMetadataExposesDueAndWindowArguments() {
        let meta = populatedCatalog().metadata(for: "reminder")
        let argumentNames = Set(meta?.arguments.map(\.name) ?? [])
        XCTAssertTrue(argumentNames.isSuperset(of: ["action", "title", "due", "window"]), "\(argumentNames)")
    }
}

final class WeatherOfferTests: XCTestCase {
    func testWeatherToolOffersToOpenWeather() async throws {
        let result = try await WeatherTool().execute(args: [:], context: ToolExecutionContext(trustState: .trusted))
        XCTAssertEqual(result.offer?.request, "open weather")
        XCTAssertTrue(result.message.hasSuffix("Want me to open the Weather app?"))
    }
}
