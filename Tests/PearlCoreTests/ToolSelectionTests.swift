import XCTest
@testable import PearlCore

final class ToolSelectionTests: XCTestCase {
    func testAllPermitsEverything() {
        XCTAssertTrue(ToolSelection.all.isUnrestricted)
        XCTAssertTrue(ToolSelection.all.permits("volume"))
        XCTAssertTrue(ToolSelection.all.permits("trash_file"))
    }

    func testAllowListOffersOnlyListedTools() {
        let selection = ToolSelection(allow: ["volume", "battery"])
        XCTAssertTrue(selection.permits("volume"))
        XCTAssertFalse(selection.permits("trash_file"))
    }

    func testEmptyAllowListOffersNothing() {
        let selection = ToolSelection(allow: [])
        XCTAssertFalse(selection.permits("volume"))
    }

    func testExcludeWinsOverAllowAndWildcard() {
        XCTAssertFalse(ToolSelection(allow: ["*"], exclude: ["trash_file"]).permits("trash_file"))
        XCTAssertFalse(ToolSelection(allow: ["trash_file"], exclude: ["trash_file"]).permits("trash_file"))
        XCTAssertTrue(ToolSelection(exclude: ["trash_file"]).permits("volume"))
        XCTAssertFalse(ToolSelection(exclude: ["*"]).permits("volume"))
    }

    func testSelectorsAreExactNamesOnly() {
        let selection = ToolSelection(allow: ["trash"])
        XCTAssertFalse(selection.permits("trash_file"))
    }

    func testAppleFMEntriesAreFiltered() {
        let entries = ["volume(level)", "battery()", "trash_file(path*, confirm)"].map { FMToolEntry(signature: $0) }
        let selected = AppleFMProvider.selectedEntries(entries, selection: ToolSelection(exclude: ["trash_file"]))
        XCTAssertEqual(selected.map(\.name), ["volume", "battery"])
        XCTAssertEqual(AppleFMProvider.selectedEntries(entries, selection: .all).count, 3)
    }

    func testConfigDecodesSelectionAndDefaultsToAll() throws {
        let withSelection = #"{"localModelTools": {"exclude": ["trash_file"]}}"#.data(using: .utf8)!
        let config = try JSONDecoder().decode(PearlConfig.self, from: withSelection)
        XCTAssertNil(config.localModelTools.allow)
        XCTAssertEqual(config.localModelTools.exclude, ["trash_file"])

        let without = try JSONDecoder().decode(PearlConfig.self, from: "{}".data(using: .utf8)!)
        XCTAssertEqual(without.localModelTools, .all)
    }

    func testConfigRoundTripsSelection() throws {
        var config = PearlConfig()
        config.localModelTools = ToolSelection(allow: ["volume"], exclude: [])
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(PearlConfig.self, from: data)
        XCTAssertEqual(decoded.localModelTools, config.localModelTools)
    }
}
