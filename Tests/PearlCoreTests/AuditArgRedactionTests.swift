import XCTest
@testable import PearlCore

/// Audit records for create and modify actions keep useful, redacted arguments, and the hash chain still verifies.
final class AuditArgRedactionTests: XCTestCase {

    private var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDirectory)
        super.tearDown()
    }

    func testTitlesAndDatesAreKept() {
        let args = ["title": "Call Sam", "start_date": "2026-11-20 17:00"]
        XCTAssertEqual(AuditArgRedactor.redact(args), args)
    }

    func testLongBodiesAreTruncatedToEightyCharacters() {
        let body = String(repeating: "a", count: 200)
        let redacted = AuditArgRedactor.redact(["body": body, "subject": "Hi"])
        XCTAssertEqual(redacted["subject"], "Hi")
        XCTAssertEqual(redacted["body"], String(repeating: "a", count: 80) + "...")
    }

    func testShortBodiesAreNotTruncated() {
        XCTAssertEqual(AuditArgRedactor.redact(["notes": "Bring laptop"])["notes"], "Bring laptop")
    }

    func testSecretKeysAndKeyPrefixedValuesAreReplaced() {
        let redacted = AuditArgRedactor.redact([
            "api_key": "abcdef123",
            "token": "xyz",
            "password": "hunter2",
            "title": "sk-abcdefghijklmnopqrstuvwxyz"
        ])
        XCTAssertEqual(redacted["api_key"], "[REDACTED]")
        XCTAssertEqual(redacted["token"], "[REDACTED]")
        XCTAssertEqual(redacted["password"], "[REDACTED]")
        XCTAssertEqual(redacted["title"], "[REDACTED]")
    }

    func testEmptyArgsStayEmptyAndNeverInventValues() {
        XCTAssertTrue(AuditArgRedactor.redact([:]).isEmpty)
    }

    func testCreateActionRecordsRedactedArgsAndTheChainStillVerifies() async throws {
        let logger = AuditLogger(directory: tempDirectory)
        let longBody = String(repeating: "x", count: 300)
        let logged = await logger.log(
            tool: "create_mail_draft",
            args: ["subject": "Invoice", "body": longBody, "token": "secret-value"],
            tier: .t3WorkspaceChanges,
            trustState: .trusted,
            success: true,
            outcome: "success"
        )
        XCTAssertTrue(logged)

        let logURL = tempDirectory.appendingPathComponent("audit.log")
        let line = try XCTUnwrap(String(contentsOf: logURL, encoding: .utf8).split(separator: "\n").last)
        let record = try JSONDecoder().decode(AuditRecord.self, from: Data(line.utf8))

        XCTAssertEqual(record.args["subject"], "Invoice")
        XCTAssertEqual(record.args["body"], String(repeating: "x", count: 80) + "...")
        XCTAssertEqual(record.args["token"], "[REDACTED]")
        XCTAssertNotEqual(record.args, [:], "Create actions must not be logged with empty args")
        XCTAssertEqual(record.recomputedHash(), record.entryHash)
        XCTAssertTrue(AuditLogVerifier().verifyFile(at: logURL).isValid)
    }
}
