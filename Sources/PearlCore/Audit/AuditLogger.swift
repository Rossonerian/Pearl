import CryptoKit
import Foundation

public struct AuditRecord: Codable, Sendable {
    public let seq: Int
    public let timestamp: String
    public let prevHash: String
    public let entryHash: String
    public let tool: String
    public let args: [String: String]
    public let tier: Int
    public let trustState: String
    public let success: Bool
    /// Lifecycle marker: `pending` (pre-execution record for T3+ actions, `success` is false until the
    /// outcome record follows), `success`, `failure`, `denied`, or `confirmation_required`. Nil on records
    /// written before this field existed; those keep their original hash payload and still verify.
    public let outcome: String?
    
    public init(seq: Int, timestamp: String, prevHash: String, entryHash: String, tool: String, args: [String: String], tier: Int, trustState: String, success: Bool, outcome: String? = nil) {
        self.seq = seq
        self.timestamp = timestamp
        self.prevHash = prevHash
        self.entryHash = entryHash
        self.tool = tool
        self.args = args
        self.tier = tier
        self.trustState = trustState
        self.success = success
        self.outcome = outcome
    }
    
    public static func formatArgs(_ args: [String: String]) -> String {
        if args.isEmpty { return "[:]" }
        return "[" + args.sorted(by: { $0.key < $1.key }).map { "\"\($0.key)\": \"\($0.value)\"" }.joined(separator: ", ") + "]"
    }
    
    public static func computeHash(
        seq: Int,
        timestamp: String,
        prevHash: String,
        tool: String,
        args: [String: String],
        tier: Int,
        trustState: String,
        success: Bool,
        outcome: String? = nil
    ) -> String {
        let formatted = formatArgs(args)
        var rawPayload = "\(seq)|\(timestamp)|\(prevHash)|\(tool)|\(formatted)|\(tier)|\(trustState)|\(success)"
        // Appended only when present so legacy records (outcome nil) hash exactly as they did before.
        if let outcome {
            rawPayload += "|outcome=\(outcome)"
        }
        let digest = SHA256.hash(data: Data(rawPayload.utf8))
        return digest.compactMap { String(format: "%02x", $0) }.joined()
    }
    
    public func recomputedHash() -> String {
        return AuditRecord.computeHash(
            seq: seq,
            timestamp: timestamp,
            prevHash: prevHash,
            tool: tool,
            args: args,
            tier: tier,
            trustState: trustState,
            success: success,
            outcome: outcome
        )
    }
}

/// Actor managing the SHA-256 hash-chained tamper-evident audit log.
///
/// Features:
/// - Full-chain verification from genesis on startup before appending.
/// - Fail-safe quarantine and explicit `isChainCorrupted` state if tampering is detected.
/// - Secret redaction prior to hashing and serialization.
/// - Durable `fsync` (`synchronize()`) disk writes.
public actor AuditLogger {
    public static let shared = AuditLogger()
    public static let genesisHash = "0000000000000000000000000000000000000000000000000000000000000000"
    
    private var lastHash: String = AuditLogger.genesisHash
    private var currentSeq: Int = 0
    private let logFileURL: URL
    
    public private(set) var isChainCorrupted: Bool = false
    public private(set) var chainIntegrityError: String? = nil
    /// Description of the most recent failed append, or nil if the last append succeeded.
    public private(set) var lastWriteError: String? = nil
    
    public init(directory: URL? = nil) {
        let dir = directory ?? PearlStoragePaths.supportDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [
            .posixPermissions: 0o700
        ])
        self.logFileURL = dir.appendingPathComponent("audit.log")
        
        // 1. Perform full-chain verification on boot
        if FileManager.default.fileExists(atPath: self.logFileURL.path) {
            let verification = AuditLogVerifier.shared.verifyFile(at: self.logFileURL)
            if !verification.isValid {
                self.isChainCorrupted = true
                self.chainIntegrityError = verification.failureReason
                NSLog("[AuditLogger] CRITICAL SECURITY ALERT: Audit log hash-chain verification failed! Reason: %@", verification.failureReason ?? "Unknown corruption")
                
                // Fail-safe quarantine: rotate corrupted log so attacker cannot obscure history
                let timestamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
                let quarantinedURL = dir.appendingPathComponent("audit_corrupted_\(timestamp).log")
                try? FileManager.default.moveItem(at: self.logFileURL, to: quarantinedURL)
                
                self.currentSeq = 0
                self.lastHash = AuditLogger.genesisHash
            } else {
                let (seq, hash) = AuditLogger.readLastState(from: self.logFileURL)
                self.currentSeq = seq
                self.lastHash = hash
            }
        } else {
            self.currentSeq = 0
            self.lastHash = AuditLogger.genesisHash
        }
    }
    
    private nonisolated static func readLastState(from logFileURL: URL) -> (seq: Int, hash: String) {
        guard let data = try? Data(contentsOf: logFileURL),
              let content = String(data: data, encoding: .utf8) else {
            return (0, AuditLogger.genesisHash)
        }
        let lines = content.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let lastLine = lines.last,
              let record = try? JSONDecoder().decode(AuditRecord.self, from: Data(lastLine.utf8)) else {
            return (0, AuditLogger.genesisHash)
        }
        return (record.seq, record.entryHash)
    }
    
    /// Appends a hash-chained record. Returns `false` when the record could not be made durable
    /// (see `lastWriteError`); the chain head is not advanced in that case.
    @discardableResult
    public func log(tool: String, args: [String: String], tier: ToolTier, trustState: TrustLevel, success: Bool, outcome: String? = nil) -> Bool {
        let nextSeq = currentSeq + 1
        let isoDate = ISO8601DateFormatter().string(from: Date())
        
        // Redact potential secrets in args
        var safeArgs: [String: String] = [:]
        for (k, v) in args {
            let sanitizedVal = KeychainService.redact(text: v)
            if k.lowercased().contains("key") || k.lowercased().contains("secret") || k.lowercased().contains("token") || v.hasPrefix("sk-") {
                safeArgs[k] = "[REDACTED]"
            } else {
                safeArgs[k] = sanitizedVal
            }
        }
        
        let hashString = AuditRecord.computeHash(
            seq: nextSeq,
            timestamp: isoDate,
            prevHash: lastHash,
            tool: tool,
            args: safeArgs,
            tier: tier.rawValue,
            trustState: trustState.rawValue,
            success: success,
            outcome: outcome
        )
        
        let record = AuditRecord(
            seq: nextSeq,
            timestamp: isoDate,
            prevHash: lastHash,
            entryHash: hashString,
            tool: tool,
            args: safeArgs,
            tier: tier.rawValue,
            trustState: trustState.rawValue,
            success: success,
            outcome: outcome
        )
        
        // Advance the chain head only after the record is durably on disk. A failed write leaves
        // seq/hash unchanged so the next entry continues the chain without a gap or a dangling hash.
        do {
            let lineData = try JSONEncoder().encode(record)
            try appendLine(lineData + Data("\n".utf8))
            currentSeq = nextSeq
            lastHash = hashString
            lastWriteError = nil
            return true
        } catch {
            lastWriteError = error.localizedDescription
            NSLog("[AuditLogger] ERROR: failed to append audit record seq=%d tool=%@: %@", nextSeq, tool, error.localizedDescription)
            return false
        }
    }
    
    /// Appends one line with fsync. Throws on any failure; never replaces existing log contents.
    /// If the write or fsync fails after bytes reached the file, they are truncated back to the
    /// pre-write offset so no torn (partial) JSON line is left in the chain.
    private func appendLine(_ data: Data) throws {
        if !FileManager.default.fileExists(atPath: logFileURL.path) {
            guard FileManager.default.createFile(atPath: logFileURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: logFileURL.path])
            }
        }
        let handle = try FileHandle(forWritingTo: logFileURL)
        defer { try? handle.close() }
        let offset = try handle.seekToEnd()
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            try? handle.truncate(atOffset: offset)
            try? handle.synchronize()
            throw error
        }
    }
}
