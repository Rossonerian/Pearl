import Foundation

/// Prepares tool arguments for the audit log. Titles, dates and short values are kept so the record stays useful.
/// Long free-text bodies are cut to 80 characters and secrets are replaced.
///
/// Redaction runs before hashing, so the stored args are exactly what the hash covers and verification still passes.
public enum AuditArgRedactor {
    public static let maxBodyLength = 80

    /// Keys whose values are free-text bodies, truncated in the audit record.
    static let bodyKeys: Set<String> = [
        "body", "content", "text", "message", "notes", "note", "description", "html", "markdown", "prompt", "snippet"
    ]

    /// Substrings that mark a key as holding a secret. The value is replaced entirely.
    static let secretKeyFragments: [String] = [
        "key", "secret", "token", "password", "passwd", "credential", "cookie", "authorization"
    ]

    public static func redact(_ args: [String: String]) -> [String: String] {
        var safe: [String: String] = [:]
        for (key, value) in args {
            let lowerKey = key.lowercased()
            if secretKeyFragments.contains(where: { lowerKey.contains($0) }) || value.hasPrefix("sk-") {
                safe[key] = "[REDACTED]"
                continue
            }
            var clean = KeychainService.redact(text: value)
            if isBodyKey(lowerKey) {
                clean = truncate(clean)
            }
            safe[key] = clean
        }
        return safe
    }

    static func isBodyKey(_ lowerKey: String) -> Bool {
        bodyKeys.contains(lowerKey) || lowerKey.hasSuffix("_body") || lowerKey.hasSuffix("_content") || lowerKey.hasSuffix("_text")
    }

    static func truncate(_ value: String) -> String {
        guard value.count > maxBodyLength else { return value }
        return String(value.prefix(maxBodyLength)) + "..."
    }
}
