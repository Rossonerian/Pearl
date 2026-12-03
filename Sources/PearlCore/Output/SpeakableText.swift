import Foundation

/// Turns reply text into something worth hearing: markdown syntax is dropped, URLs become "a link to <site>",
/// and file paths are read as their file name. The HUD keeps the full text.
public enum SpeakableText {
    /// Spoken once where a fenced code block was removed from streamed speech.
    public static let codeBlockNotice = "The code is shown in the HUD."

    /// `https://example.com/a/b?c` -> host `example.com`.
    private static let urlRegex = try! NSRegularExpression(
        pattern: #"\bhttps?://([A-Za-z0-9.\-]+)[^\s)\]]*"#,
        options: [.caseInsensitive]
    )

    /// Absolute, home-relative or multi-segment relative paths whose last segment has an extension,
    /// e.g. `~/Documents/q3.pdf`, `/tmp/a/b.txt`, `Sources/PearlVoice/SentenceChunker.swift`.
    private static let pathRegex = try! NSRegularExpression(
        pattern: #"(?<![\w/.])(?:~/|/)?(?:[\w.\-]+/)+([\w\-]+(?:\.[\w\-]+)*\.[A-Za-z][A-Za-z0-9]{0,7})\b"#,
        options: []
    )

    public static func make(from text: String) -> String {
        var result = OutputDirector.shared.stripMarkdownForSpeech(text)
        result = replace(urlRegex, in: result, with: "a link to $1")
        result = replace(pathRegex, in: result, with: "$1")
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
}

/// Removes fenced code blocks from streamed text, where a fence can be split across deltas.
/// Text outside fences passes through unchanged, and the language tag after an opening fence is dropped with the block.
/// A removed block is replaced once by `SpeakableText.codeBlockNotice`.
public struct StreamingCodeFenceFilter: Sendable {
    private var insideFence = false
    /// Backticks seen at the end of the last delta, not yet known to be inline code or a fence.
    private var pendingTicks = 0

    public init() {}

    public mutating func filter(_ delta: String) -> String {
        var out = ""
        for char in delta {
            if char == "`" {
                pendingTicks += 1
                continue
            }
            out += resolvePendingTicks()
            if insideFence {
                continue
            }
            out.append(char)
        }
        return out
    }

    /// Call when the stream ends. Returns any text still held back.
    public mutating func finish() -> String {
        let out = resolvePendingTicks()
        reset()
        return out
    }

    public mutating func reset() {
        insideFence = false
        pendingTicks = 0
    }

    private mutating func resolvePendingTicks() -> String {
        defer { pendingTicks = 0 }
        if pendingTicks >= 3 {
            insideFence.toggle()
            // Entering a block: say once that the code is on screen. Leaving it: say nothing.
            return insideFence ? " \(SpeakableText.codeBlockNotice) " : ""
        }
        if pendingTicks > 0 && !insideFence {
            return String(repeating: "`", count: pendingTicks)
        }
        return ""
    }
}
