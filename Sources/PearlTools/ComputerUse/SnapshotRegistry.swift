@preconcurrency import ApplicationServices
import PearlCore
import Foundation

/// Where a snapshot element can be acted on. Lives only as long as its snapshot is kept in the registry.
struct ElementTarget: @unchecked Sendable {
    enum Kind: @unchecked Sendable {
        case accessibility(AXUIElement)
        case ocr(CGRect)          // global screen rect, top-left origin
    }
    let kind: Kind
    let label: String
    /// AX role and subrole and enabled state at observation time, re-checked before acting.
    let rawRole: String
    let rawSubrole: String
    let enabled: Bool

    init(kind: Kind, label: String, rawRole: String = "", rawSubrole: String = "", enabled: Bool = true) {
        self.kind = kind
        self.label = label
        self.rawRole = rawRole
        self.rawSubrole = rawSubrole
        self.enabled = enabled
    }
}

/// Maps snapshot element ids to live targets. The executor resolves ids against the SAME snapshot
/// that was observed, so a model that refers to an old snapshot cannot hit the wrong element.
final class SnapshotRegistry: @unchecked Sendable {
    static let shared = SnapshotRegistry()

    private struct Entry {
        let key: String
        let createdAt: Date
        let targets: [Int: ElementTarget]
        let facts: SnapshotFacts
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private let maxEntries = 4
    private let ttl: TimeInterval = 120

    /// Identity of a snapshot: its own UUID.
    static func key(for snapshot: ScreenSnapshot) -> String {
        snapshot.id.uuidString
    }

    func register(snapshot: ScreenSnapshot, targets: [Int: ElementTarget], facts: SnapshotFacts = SnapshotFacts()) {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        entries.removeAll { now.timeIntervalSince($0.createdAt) > ttl }
        entries.append(Entry(key: Self.key(for: snapshot), createdAt: now, targets: targets, facts: facts))
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
    }

    /// Returns the target for an id in this exact snapshot, or nil when the snapshot is unknown or stale.
    func target(for snapshot: ScreenSnapshot, id: Int) -> ElementTarget? {
        entry(for: snapshot)?.targets[id]
    }

    /// Facts captured with this exact snapshot, or nil when it is unknown or stale.
    func facts(for snapshot: ScreenSnapshot) -> SnapshotFacts? {
        entry(for: snapshot)?.facts
    }

    private func entry(for snapshot: ScreenSnapshot) -> Entry? {
        let key = Self.key(for: snapshot)
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        guard let entry = entries.last(where: { $0.key == key }),
              now.timeIntervalSince(entry.createdAt) <= ttl else {
            return nil
        }
        return entry
    }
}
