import AppKit
import PearlCore

/// Persists the last conversation turns to `history.json` in Pearl's support directory.
///
/// The file holds the newest turn first (reverse-chronological). In memory, `HUDView` keeps the oldest turn first
/// so that appending is cheap. Reads and writes are small and run on the main thread.
enum HUDHistoryStore {
    static let fileName = "history.json"

    static var fileURL: URL {
        PearlStoragePaths.supportDirectory.appendingPathComponent(fileName)
    }

    /// Loads the stored turns, oldest first. Returns an empty list when the file is missing or unreadable.
    static func load() -> [HUDTurnRecord] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let newestFirst = try? decoder.decode([HUDTurnRecord].self, from: data) else {
            NSLog("[Pearl] Conversation history could not be read; starting empty.")
            return []
        }
        return Array(newestFirst.prefix(HUDView.maxTurnRecords).reversed())
    }

    /// Writes the most recent turns, newest first. `records` is oldest first, as held in memory.
    static func save(_ records: [HUDTurnRecord]) {
        let newestFirst = Array(records.suffix(HUDView.maxTurnRecords).reversed())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try encoder.encode(newestFirst)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            NSLog("[Pearl] Conversation history could not be saved: %@", error.localizedDescription)
        }
    }
}

/// Decides which turns are kept in history. One-off device commands (volume, timers, battery, time) are answered
/// immediately and are not conversation, so they are not recorded.
enum HUDHistoryPolicy {
    private static let oneOffPattern = try! NSRegularExpression(
        pattern: #"\b(volume|mute|unmute|brightness|timer|alarm|battery|what(?:'s| is) the time|what time|time is it|what(?:'s| is) the date|what day)\b"#,
        options: [.caseInsensitive]
    )

    static func isOneOff(_ utterance: String) -> Bool {
        let range = NSRange(utterance.startIndex..., in: utterance)
        return oneOffPattern.firstMatch(in: utterance, options: [], range: range) != nil
    }
}
