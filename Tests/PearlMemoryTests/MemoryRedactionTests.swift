import XCTest
import Foundation
import PearlCore
@testable import PearlMemory

final class MemoryRedactorTests: XCTestCase {
    func testKnownTokenFormatsAreReplaced() {
        let samples = [
            "sk-ant-api03-abcdefghijklmnopqrstuvwxyz012345",
            "ghp_abcdefghijklmnopqrstuvwxyz0123456789",
            "github_pat_11ABCDEFG0123456789_abcdefghijklmnop",
            "xoxb-1234567890-abcdefghij",
            "AKIAABCDEFGHIJKLMNOP"
        ]
        for secret in samples {
            let out = MemoryRedactor.redact("my key is \(secret) ok")
            XCTAssertFalse(out.contains(secret), "\(secret) survived: \(out)")
            XCTAssertTrue(out.contains(MemoryRedactor.placeholder))
            XCTAssertTrue(out.hasPrefix("my key is "))
        }
    }

    func testAssignmentsKeepTheNameAndDropTheValue() {
        XCTAssertEqual(MemoryRedactor.redact("password: hunter2"), "password: [REDACTED]")
        XCTAssertEqual(MemoryRedactor.redact("API_KEY=abc123def"), "API_KEY=[REDACTED]")
        XCTAssertEqual(MemoryRedactor.redact("wifi password is Tr0ub4dor today"), "wifi password is [REDACTED] today")
        XCTAssertEqual(MemoryRedactor.redact("Authorization: Bearer abcdefghijklmnop"), "Authorization: Bearer [REDACTED]")
    }

    func testPrivateKeyBlockIsRemovedWhole() {
        let text = """
        deploy key:
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAA
        -----END OPENSSH PRIVATE KEY-----
        """
        let out = MemoryRedactor.redact(text)
        XCTAssertFalse(out.contains("b3BlbnNzaC1rZXktdjEAAAAA"))
        XCTAssertFalse(out.contains("BEGIN OPENSSH"))
        XCTAssertTrue(out.contains(MemoryRedactor.placeholder))
    }

    func testOrdinaryFactsAreUnchanged() {
        let facts = [
            "Prefers concise terminal responses",
            "The token limit for Apple FM is about 4096",
            "Favorite project is Pearl, commit 3aec0de",
            "Meeting with Sam is at 3pm"
        ]
        for fact in facts {
            XCTAssertEqual(MemoryRedactor.redact(fact), fact)
        }
    }

    func testRedactionIsIdempotent() {
        let once = MemoryRedactor.redact("token: abc123 and sk-ant-abcdefghijklmnopqrst")
        XCTAssertEqual(MemoryRedactor.redact(once), once)
    }
}

final class MemoryStoreRedactionTests: XCTestCase {
    var tempDirectory: URL!
    var store: MemoryStore!

    override func setUp() async throws {
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PearlMemoryRedaction_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        store = try MemoryStore(baseDirectory: tempDirectory)
    }

    override func tearDown() async throws {
        if let dir = tempDirectory {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    func testSavedItemIsRedactedInDatabaseAndMarkdown() async throws {
        let secret = "sk-ant-api03-SECRETSECRETSECRET123"
        let item = MemoryItem(id: "fact_key", category: .semantic, content: "Work API key is \(secret)")
        let saved = try await store.saveItem(item)
        XCTAssertFalse(saved.item.content.contains(secret))

        let stored = await store.getItem(id: "fact_key")
        XCTAssertEqual(stored?.content, "Work API key is [REDACTED]")

        let facts = try String(contentsOf: store.factsURL, encoding: .utf8)
        XCTAssertFalse(facts.contains(secret), "facts.md contains the secret")
        XCTAssertTrue(facts.contains("Work API key is [REDACTED]"))
    }

    func testProfileIsRedacted() async throws {
        try await store.setProfile("# User Profile\n- Home wifi password: hunter2\n- Lives in Pune")
        let profile = await store.getProfile()
        XCTAssertFalse(profile.contains("hunter2"))
        XCTAssertTrue(profile.contains("Lives in Pune"))
    }
}
