import XCTest
@testable import PearlCore

final class V3RobustnessTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("V3Robustness_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        PearlStoragePaths.setOverrideSupportDirectory(tempDir)
        KeychainService.shared.setInMemoryStoreEnabled(true)
    }

    override func tearDownWithError() throws {
        KeychainService.shared.setInMemoryStoreEnabled(false)
        PearlStoragePaths.setOverrideSupportDirectory(nil)
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        try super.tearDownWithError()
    }

    // MARK: - PearlConfig: unreadable config is backed up, never overwritten

    func testCorruptConfigIsBackedUpBeforeDefaultsAreRestored() throws {
        let configURL = PearlConfig.defaultConfigFileURL
        let garbage = Data("{ this is not valid json".utf8)
        try garbage.write(to: configURL)

        let loaded = PearlConfig.load()

        XCTAssertEqual(loaded.hotkey, PearlConfig().hotkey, "Defaults should be used for an unreadable config")

        let backups = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
            .filter { $0.hasPrefix("config.json.corrupt-") }
        XCTAssertEqual(backups.count, 1, "Exactly one backup of the unreadable config should exist")
        let backedUp = try Data(contentsOf: tempDir.appendingPathComponent(backups[0]))
        XCTAssertEqual(backedUp, garbage, "Backup must contain the user's original bytes")
    }

    // MARK: - PearlConfig: Firecrawl key lives in Keychain, not in config.json

    func testFirecrawlKeyIsMovedToKeychainAndBlankedOnDisk() throws {
        var config = PearlConfig()
        config.firecrawlApiKey = "fc-test-key-12345"
        config.save()

        let onDisk = try String(contentsOf: PearlConfig.defaultConfigFileURL, encoding: .utf8)
        XCTAssertFalse(onDisk.contains("fc-test-key-12345"), "Firecrawl key must not be written to config.json")
        XCTAssertEqual(
            try KeychainService.shared.loadKey(account: PearlConfig.firecrawlKeychainAccount),
            "fc-test-key-12345"
        )

        let reloaded = PearlConfig.load()
        XCTAssertNil(reloaded.firecrawlApiKey, "Reload should not reintroduce a plaintext key")
    }

    // MARK: - MLXProvider: subprocess output larger than a pipe buffer must not deadlock

    func testSubprocessLargeOutputDoesNotDeadlock() throws {
        let output = try MLXProvider.runSubprocess(
            path: "/bin/sh",
            arguments: ["-c", "head -c 300000 /dev/zero | tr '\\0' x"],
            timeout: 30
        )
        XCTAssertFalse(output.timedOut)
        XCTAssertEqual(output.status, 0)
        XCTAssertEqual(output.stdout.count, 300_000)
    }

    func testSubprocessTimeoutTerminatesChild() throws {
        let start = Date()
        let output = try MLXProvider.runSubprocess(path: "/bin/sleep", arguments: ["30"], timeout: 0.5)
        XCTAssertTrue(output.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 15)
    }

    func testSubprocessIgnoringSIGTERMIsKilled() throws {
        let start = Date()
        let output = try MLXProvider.runSubprocess(
            path: "/bin/sh",
            arguments: ["-c", "trap '' TERM; sleep 30"],
            timeout: 0.5
        )
        XCTAssertTrue(output.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
    }

    // MARK: - AuditLogger: chain head advances only after a successful write

    func testAuditFailedAppendLeavesLogByteIdentical() async throws {
        let dir = tempDir.appendingPathComponent("audit-readonly", isDirectory: true)
        let logger = AuditLogger(directory: dir)
        let logURL = dir.appendingPathComponent("audit.log")
        await logger.log(tool: "t", args: [:], tier: .t0Observe, trustState: .trusted, success: true)
        let before = try Data(contentsOf: logURL)

        // Make the existing log unwritable so the open for append fails; nothing may change on disk.
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: logURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logURL.path) }
        let ok = await logger.log(tool: "t", args: [:], tier: .t0Observe, trustState: .trusted, success: true)
        XCTAssertFalse(ok)
        let writeError = await logger.lastWriteError
        XCTAssertNotNil(writeError)
        XCTAssertEqual(try Data(contentsOf: logURL), before)
    }

    func testAuditFailedWriteDoesNotAdvanceChain() async throws {
        let dir = tempDir.appendingPathComponent("audit", isDirectory: true)
        let logger = AuditLogger(directory: dir)
        let logURL = dir.appendingPathComponent("audit.log")

        // Block the log path with a directory so the append fails.
        try FileManager.default.createDirectory(at: logURL, withIntermediateDirectories: true)
        await logger.log(tool: "t", args: [:], tier: .t0Observe, trustState: .trusted, success: true)
        let failure = await logger.lastWriteError
        XCTAssertNotNil(failure, "A failed append must be surfaced")

        // Unblock and log again: the record must be seq 1 chained from genesis.
        try FileManager.default.removeItem(at: logURL)
        await logger.log(tool: "t", args: [:], tier: .t0Observe, trustState: .trusted, success: true)
        let recovered = await logger.lastWriteError
        XCTAssertNil(recovered)

        let lines = try String(contentsOf: logURL, encoding: .utf8)
            .split(separator: "\n")
        XCTAssertEqual(lines.count, 1)
        let record = try JSONDecoder().decode(AuditRecord.self, from: Data(lines[0].utf8))
        XCTAssertEqual(record.seq, 1)
        XCTAssertEqual(record.prevHash, AuditLogger.genesisHash)
        XCTAssertTrue(record.entryHash == record.recomputedHash())
    }

    // MARK: - TaskStore / JobStore: in-memory fallback opens

    func testInMemoryFallbackStoresOpen() throws {
        XCTAssertNoThrow(try TaskStore(databaseURL: TaskStore.inMemoryDatabaseURL))
        XCTAssertNoThrow(try JobStore(databaseURL: JobStore.inMemoryDatabaseURL))
    }
}
