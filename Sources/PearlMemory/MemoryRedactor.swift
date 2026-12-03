import Foundation

/// Removes credentials from memory text before it reaches `memory.sqlite`, `profile.md` or `facts.md`.
///
/// Memory is plain, inspectable storage, so a key the user mentions in passing ("remember my token is …")
/// must not be kept. The secret is replaced and the rest of the sentence is kept.
public enum MemoryRedactor {
    public static let placeholder = "[REDACTED]"

    /// PEM private key blocks, kept whole including the BEGIN/END lines.
    private static let privateKeyBlock = try! NSRegularExpression(
        pattern: #"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"#,
        options: []
    )

    /// Well-known token formats: Anthropic/OpenAI style `sk-`, GitHub, Slack, AWS access key IDs.
    private static let knownTokens = try! NSRegularExpression(
        pattern: #"\b(sk-[A-Za-z0-9_\-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|xox[abprs]-[A-Za-z0-9\-]{10,}|AKIA[0-9A-Z]{16})\b"#,
        options: []
    )

    /// `Bearer <token>`: keeps the word, replaces the token.
    private static let bearer = try! NSRegularExpression(
        pattern: #"(\bBearer\s+)[A-Za-z0-9_\-\.=]{12,}"#,
        options: [.caseInsensitive]
    )

    /// `password: x`, `api_key=x`, `secret = x`, `token: x`: keeps the name, replaces the value.
    private static let assignment = try! NSRegularExpression(
        pattern: #"(\b(?:password|passwd|passcode|pwd|secret|api[_ \-]?key|access[_ \-]?key|auth[_ \-]?token|access[_ \-]?token|token)\b\s*[:=]\s*)(?!\[REDACTED\])\S+"#,
        options: [.caseInsensitive]
    )

    /// "my password is x": only for password-like words, where "is" reliably introduces the secret.
    private static let spokenPassword = try! NSRegularExpression(
        pattern: #"(\b(?:password|passwd|passcode|pin)\s+is\s+)(?!\[REDACTED\])\S+"#,
        options: [.caseInsensitive]
    )

    public static func redact(_ text: String) -> String {
        var result = text
        result = replace(privateKeyBlock, in: result, with: placeholder)
        result = replace(knownTokens, in: result, with: placeholder)
        result = replace(bearer, in: result, with: "$1" + placeholder)
        result = replace(assignment, in: result, with: "$1" + placeholder)
        result = replace(spokenPassword, in: result, with: "$1" + placeholder)
        return result
    }

    /// The item with its content redacted. Every other field is unchanged.
    public static func redacted(_ item: MemoryItem) -> MemoryItem {
        var copy = item
        copy.content = redact(item.content)
        return copy
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}
