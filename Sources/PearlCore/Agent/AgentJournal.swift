import Foundation

/// Lifecycle of one agent run. `done`, `failed` and `stopped` are terminal.
public enum AgentRunState: String, Codable, Sendable, Equatable {
    case planning
    case acting
    case waitingForUser
    case paused
    case done
    case failed
    case stopped

    public var isFinished: Bool {
        switch self {
        case .done, .failed, .stopped: return true
        case .planning, .acting, .waitingForUser, .paused: return false
        }
    }
}

/// Durable record of one agent run: enough to list it, show it and continue it after a restart.
public struct AgentRunRecord: Codable, Sendable, Identifiable {
    public let id: UUID
    public let goal: String
    public let context: String
    public var plan: [String]
    public var steps: [AgentStepRecord]
    public var state: AgentRunState
    public var summary: String
    public let startedAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        goal: String,
        context: String = "",
        plan: [String] = [],
        steps: [AgentStepRecord] = [],
        state: AgentRunState = .planning,
        summary: String = "",
        startedAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.goal = goal
        self.context = context
        self.plan = plan
        self.steps = steps
        self.state = state
        self.summary = summary
        self.startedAt = startedAt
        self.updatedAt = updatedAt
    }

    public var isFinished: Bool { state.isFinished }
}

/// Persists agent runs as one JSON file per run under `PearlStoragePaths.supportDirectory/agent-runs`.
///
/// JobStore was not reused: its `PlanStep` stores a tool name plus `[String: String]` arguments, which cannot
/// hold an `AgentAction` losslessly, and its job statuses have no "stopped" state.
public actor AgentJournal {
    public static var defaultDirectory: URL {
        PearlStoragePaths.supportDirectory.appendingPathComponent("agent-runs", isDirectory: true)
    }

    public nonisolated let directory: URL

    public init(directory: URL? = nil) throws {
        let dir = directory ?? Self.defaultDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [
            .posixPermissions: 0o700
        ])
        self.directory = dir
    }

    /// Writes the run atomically, replacing any earlier version with the same id.
    public func save(_ run: AgentRunRecord) throws {
        let data = try Self.encoder.encode(run)
        let url = fileURL(for: run.id)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public func load(id: UUID) throws -> AgentRunRecord? {
        let url = fileURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Self.decoder.decode(AgentRunRecord.self, from: Data(contentsOf: url))
    }

    /// Every run that has not reached a terminal state, oldest first. Unreadable files are skipped and logged.
    public func loadUnfinished() throws -> [AgentRunRecord] {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var runs: [AgentRunRecord] = []
        for file in files where file.pathExtension == "json" {
            do {
                let run = try Self.decoder.decode(AgentRunRecord.self, from: Data(contentsOf: file))
                if !run.isFinished { runs.append(run) }
            } catch {
                NSLog("[AgentJournal] skipping unreadable run file %@: %@", file.lastPathComponent, "\(error)")
            }
        }
        return runs.sorted { $0.startedAt < $1.startedAt }
    }

    /// Marks a stored run as finished with the given terminal state. Throws if the run does not exist.
    public func markFinished(id: UUID, state: AgentRunState, summary: String) throws {
        guard var run = try load(id: id) else {
            throw AgentJournalError.runNotFound(id)
        }
        run.state = state
        run.summary = summary
        run.updatedAt = Date()
        try save(run)
    }

    private func fileURL(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder = JSONDecoder()
}

public enum AgentJournalError: Error, LocalizedError, Sendable {
    case runNotFound(UUID)

    public var errorDescription: String? {
        switch self {
        case .runNotFound(let id): return "Agent run not found: \(id.uuidString)"
        }
    }
}
