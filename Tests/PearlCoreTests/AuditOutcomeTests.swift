import XCTest
@testable import PearlCore

final class AuditOutcomeTests: XCTestCase {

    private func line(seq: Int, prevHash: String, outcome: String?) -> (line: String, hash: String) {
        let timestamp = "2026-11-18T09:00:0\(seq)Z"
        let hash = AuditRecord.computeHash(
            seq: seq, timestamp: timestamp, prevHash: prevHash, tool: "trash_file",
            args: ["path": "/tmp/a"], tier: 3, trustState: "trusted", success: outcome == "success", outcome: outcome
        )
        let record = AuditRecord(
            seq: seq, timestamp: timestamp, prevHash: prevHash, entryHash: hash, tool: "trash_file",
            args: ["path": "/tmp/a"], tier: 3, trustState: "trusted", success: outcome == "success", outcome: outcome
        )
        let data = try! JSONEncoder().encode(record)
        return (String(decoding: data, as: UTF8.self), hash)
    }

    func testPendingThenSuccessChainVerifies() {
        let pending = line(seq: 1, prevHash: AuditLogVerifier.genesisHash, outcome: "pending")
        let done = line(seq: 2, prevHash: pending.hash, outcome: "success")
        let result = AuditLogVerifier().verifyLines([pending.line, done.line])
        XCTAssertTrue(result.isValid, result.failureReason ?? "")
        XCTAssertEqual(result.totalRecords, 2)
    }

    func testOutcomeIsCoveredByTheHash() {
        let pending = line(seq: 1, prevHash: AuditLogVerifier.genesisHash, outcome: "pending")
        // Rewriting a pending attempt into a success must be detected.
        let forged = pending.line.replacingOccurrences(of: "\"outcome\":\"pending\"", with: "\"outcome\":\"success\"")
        XCTAssertNotEqual(forged, pending.line)
        XCTAssertFalse(AuditLogVerifier().verifyLines([forged]).isValid)
    }

    func testLegacyRecordsWithoutOutcomeStillVerify() {
        // Written before the outcome field existed: no "outcome" key, hash computed without it.
        let legacyHash = AuditRecord.computeHash(
            seq: 1, timestamp: "2026-11-01T08:00:00Z", prevHash: AuditLogVerifier.genesisHash,
            tool: "volume", args: ["level": "40"], tier: 0, trustState: "trusted", success: true
        )
        let legacyLine = """
        {"seq":1,"timestamp":"2026-11-01T08:00:00Z","prevHash":"\(AuditLogVerifier.genesisHash)","entryHash":"\(legacyHash)","tool":"volume","args":{"level":"40"},"tier":0,"trustState":"trusted","success":true}
        """
        let decoded = try? JSONDecoder().decode(AuditRecord.self, from: Data(legacyLine.utf8))
        XCTAssertNil(decoded?.outcome)
        XCTAssertTrue(AuditLogVerifier().verifyLines([legacyLine]).isValid)
    }
}
