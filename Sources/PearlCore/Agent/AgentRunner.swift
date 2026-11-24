import Foundation

public struct AgentRunResult: Sendable {
    public let runID: UUID
    /// `done`, `failed` or `stopped`.
    public let state: AgentRunState
    public let summary: String
    public let steps: [AgentStepRecord]

    public init(runID: UUID, state: AgentRunState, summary: String, steps: [AgentStepRecord]) {
        self.runID = runID
        self.state = state
        self.summary = summary
        self.steps = steps
    }
}

// MARK: - Action helpers shared by the runner, the brain and the audit trail

extension AgentAction {
    /// Human-readable description for the HUD, the confirmation prompt and the brain history.
    public var agentDescription: String {
        switch self {
        case .openApp(let name): return "open app \(name)"
        case .openURL(let url): return "open URL \(url)"
        case .openFile(let path): return "open file \(path)"
        case .press(let id): return "press element \(id)"
        case .setText(let id, let text): return "type \"\(text)\" into element \(id)"
        case .selectMenu(let path): return "select menu \(path.joined(separator: " > "))"
        case .keyShortcut(let keys): return "press shortcut \(keys)"
        case .scroll(let id, let direction):
            let target = id.map { "element \($0)" } ?? "the window"
            return "scroll \(direction.rawValue) in \(target)"
        case .runSkill(let name, let args): return "run skill \(name)\(Self.formatArguments(args))"
        case .runTool(let name, let args): return "run tool \(name)\(Self.formatArguments(args))"
        case .wait(let seconds): return "wait \(seconds) s"
        case .ask(let question): return "ask the user: \(question)"
        case .done(let summary): return "finish: \(summary)"
        case .fail(let reason): return "give up: \(reason)"
        }
    }

    /// Stable name used as the audit tool name (`agent.<kindName>`).
    public var kindName: String {
        switch self {
        case .openApp: return "open_app"
        case .openURL: return "open_url"
        case .openFile: return "open_file"
        case .press: return "press"
        case .setText: return "set_text"
        case .selectMenu: return "select_menu"
        case .keyShortcut: return "key_shortcut"
        case .scroll: return "scroll"
        case .runSkill: return "run_skill"
        case .runTool: return "run_tool"
        case .wait: return "wait"
        case .ask: return "ask"
        case .done: return "done"
        case .fail: return "fail"
        }
    }

    /// Arguments written to the audit log. Typed text is reduced to its length so it is never stored.
    var auditArguments: [String: String] {
        switch self {
        case .openApp(let name): return ["app": name]
        case .openURL(let url): return ["url": url]
        case .openFile(let path): return ["path": path]
        case .press(let id): return ["elementID": "\(id)"]
        case .setText(let id, let text): return ["elementID": "\(id)", "textLength": "\(text.count)"]
        case .selectMenu(let path): return ["menu": path.joined(separator: " > ")]
        case .keyShortcut(let keys): return ["shortcut": keys]
        case .scroll(let id, let direction):
            var args = ["direction": direction.rawValue]
            if let id { args["elementID"] = "\(id)" }
            return args
        case .runSkill(let name, let args): return ["skill": name, "argNames": args.keys.sorted().joined(separator: ",")]
        case .runTool(let name, let args): return ["tool": name, "argNames": args.keys.sorted().joined(separator: ",")]
        case .wait(let seconds): return ["seconds": "\(seconds)"]
        case .ask: return [:]
        case .done: return [:]
        case .fail: return [:]
        }
    }

    /// Actions after which the screen is expected to change. A successful one that leaves the screen
    /// untouched is treated as a failure.
    var expectsVisibleChange: Bool {
        switch self {
        case .press, .setText, .selectMenu, .keyShortcut: return true
        default: return false
        }
    }

    private static func formatArguments(_ args: [String: String]) -> String {
        guard !args.isEmpty else { return "" }
        return " (" + args.keys.sorted().map { "\($0)=\(args[$0] ?? "")" }.joined(separator: ", ") + ")"
    }
}

// MARK: - Runner

/// Runs one goal at a time: plan, then loop observe → decide → gate by risk → act → verify.
///
/// Safety rules enforced here, not only by the executor:
/// - `.forbidden` actions are never executed; the brain is told they were refused.
/// - `.confirm` actions run only after `human.confirm` approves them.
/// - Typing into a secure element is always forbidden.
/// - Once the screen has supplied text, runTool / runSkill / openURL need confirmation for the rest of the run
///   (per-run `TaintTracker`). Screen text is never used to lower a risk level.
public actor AgentRunner {
    public static let maxPlanSteps = 8
    /// Consecutive declines before the runner asks the user for guidance.
    public static let declinesBeforeAsking = 2

    private let brain: AgentBrain
    private let observer: ScreenObserving
    private let executor: ActionExecuting
    private let human: AgentHumanChannel
    private let budget: AgentBudget
    private let journal: AgentJournal
    private let killSwitch: KillSwitch
    private let auditLog: AuditLogger

    /// Delay before re-reading the screen when the executor did not return a snapshot. Tests set this to 0.
    private var settleDelay: TimeInterval = 0.3

    private var activeRunID: UUID?
    private var pauseRequested = false
    private var stopRequested = false

    public init(
        brain: AgentBrain,
        observer: ScreenObserving,
        executor: ActionExecuting,
        human: AgentHumanChannel,
        budget: AgentBudget = .init(),
        journal: AgentJournal,
        killSwitch: KillSwitch = .shared,
        auditLog: AuditLogger = .shared
    ) {
        self.brain = brain
        self.observer = observer
        self.executor = executor
        self.human = human
        self.budget = budget
        self.journal = journal
        self.killSwitch = killSwitch
        self.auditLog = auditLog
    }

    public func setSettleDelay(_ seconds: TimeInterval) {
        settleDelay = max(0, seconds)
    }

    // MARK: Control

    /// Pauses the active run before its next step. Has no effect when idle.
    public func pause() { pauseRequested = true }

    public func resume() { pauseRequested = false }

    /// Stops the active run before its next step. A step already executing finishes first.
    public func stop() { stopRequested = true }

    // MARK: Runs

    public func run(goal: String, context: String = "") async -> AgentRunResult {
        await start(AgentRunRecord(goal: goal, context: context, startedAt: Date()), needsPlan: true)
    }

    /// Continues a run loaded from the journal. Re-plans only when the stored plan is empty.
    public func continueRun(_ record: AgentRunRecord) async -> AgentRunResult {
        await start(record, needsPlan: record.plan.isEmpty)
    }

    private func start(_ initial: AgentRunRecord, needsPlan: Bool) async -> AgentRunResult {
        var record = initial
        if activeRunID != nil {
            return AgentRunResult(runID: record.id, state: .failed, summary: "Another agent run is already in progress.", steps: [])
        }
        if killSwitch.isAborted {
            return await finish(&record, .stopped, "Kill switch is engaged. Reset it before starting a run.")
        }

        activeRunID = record.id
        pauseRequested = false
        stopRequested = false
        let handlerID = killSwitch.onTrigger { [weak self] _ in
            Task { await self?.stop() }
        }
        let taint = TaintTracker()
        defer {
            killSwitch.removeHandler(handlerID)
            activeRunID = nil
            // Taint is per run: clear it so it cannot leak into the next run or into the shared tracker.
            taint.reset()
        }

        let deadline = Date().addingTimeInterval(budget.maxDuration)
        var failures = 0
        var declineStreak = 0
        var replanned = false
        var current: ScreenSnapshot?

        if needsPlan {
            await report(record, .planning, "Planning")
            do {
                record.plan = try await makePlan(goal: record.goal, context: record.context)
            } catch {
                return await finish(&record, .failed, "Could not plan: \(error.localizedDescription)")
            }
            record.state = .planning
            await save(record)
        }

        while true {
            await waitWhilePaused(record)
            if let reason = haltReason(record: record, deadline: deadline) {
                return await finish(&record, .stopped, reason)
            }

            // Observe (the previous step's after-snapshot is reused when available).
            let snapshot: ScreenSnapshot
            if let known = current {
                snapshot = known
            } else {
                do {
                    snapshot = try await observer.snapshot()
                } catch {
                    if let end = await registerFailure(&record, &failures, &replanned, "Could not read the screen: \(error.localizedDescription)") {
                        return end
                    }
                    continue
                }
            }
            current = snapshot
            if !snapshot.visibleText.isEmpty {
                taint.markTainted(source: "screen", reason: "Visible text in \(snapshot.appName)")
            }
            let tainted = taint.currentState.isTainted

            // Decide.
            let action: AgentAction
            do {
                action = try await brain.nextAction(goal: record.goal, plan: record.plan, history: record.steps, snapshot: snapshot)
            } catch {
                NSLog("[AgentRunner] brain error: %@", "\(error)")
                await report(record, .acting, "Model error: \(error.localizedDescription)")
                if let end = await registerFailure(&record, &failures, &replanned, "Model error: \(error.localizedDescription)") {
                    return end
                }
                continue
            }

            // A stop or kill that arrived while the model was deciding must prevent any new action.
            if stopRequested || killSwitch.isAborted { continue }

            // Terminal actions.
            switch action {
            case .done(let summary):
                appendStep(&record, action, risk: .safe, succeeded: true, message: summary)
                await save(record)
                return await finish(&record, .done, summary)
            case .fail(let reason):
                appendStep(&record, action, risk: .safe, succeeded: false, message: reason)
                await save(record)
                return await finish(&record, .failed, reason)
            case .ask(let question):
                await report(record, .waitingForUser, question)
                let answer = await human.ask(question)
                if stopRequested || killSwitch.isAborted { continue }
                let trimmed = answer?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if trimmed.isEmpty {
                    appendStep(&record, action, risk: .safe, succeeded: false, message: "The user did not answer.")
                    await save(record)
                    if let end = await registerFailure(&record, &failures, &replanned, "No answer to question") { return end }
                } else {
                    appendStep(&record, action, risk: .safe, succeeded: true, message: "User answered: \(trimmed)")
                    await save(record)
                    failures = 0
                }
                continue
            default:
                break
            }

            // Risk gate.
            let risk = gatedRisk(for: action, in: snapshot, tainted: tainted)
            let description = "\(action.agentDescription) (in \(snapshot.appName))"

            if risk == .forbidden {
                let message = "Refused by policy: \(action.agentDescription)"
                appendStep(&record, action, risk: risk, succeeded: false, message: message)
                await audit(action, risk: risk, runID: record.id, tainted: tainted, outcome: "denied", success: false)
                await save(record)
                if let end = await registerFailure(&record, &failures, &replanned, message) { return end }
                continue
            }

            var userConfirmed = false
            if risk == .confirm {
                await report(record, .waitingForUser, "Confirm: \(description)")
                let approved = await human.confirm(description, risk: .confirm)
                if stopRequested || killSwitch.isAborted { continue }
                if !approved {
                    let message = "User declined: \(action.agentDescription)"
                    appendStep(&record, action, risk: risk, succeeded: false, message: message)
                    await audit(action, risk: risk, runID: record.id, tainted: tainted, outcome: "denied", success: false)
                    await save(record)
                    declineStreak += 1
                    if declineStreak >= Self.declinesBeforeAsking {
                        declineStreak = 0
                        let question = "You declined the last \(Self.declinesBeforeAsking) actions. What should I do instead?"
                        await report(record, .waitingForUser, question)
                        let guidance = await human.ask(question)
                        let text = guidance?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        appendStep(&record, .ask(question: question), risk: .safe, succeeded: !text.isEmpty,
                                   message: text.isEmpty ? "No guidance from the user." : "User guidance: \(text)")
                        await save(record)
                    }
                    continue
                }
                declineStreak = 0
                userConfirmed = true
            }

            // Act. `userConfirmed` is true only for a .confirm action the human approved just now.
            await report(record, .acting, description)
            let outcome: ActionOutcome
            do {
                // nil (not .clean) when untainted so the global tracker still applies.
                let runTaint: TaintState? = tainted
                    ? .tainted(source: "agent_screen", reason: "Screen or external content observed during agent run")
                    : nil
                outcome = try await executor.execute(action, in: snapshot, userConfirmed: userConfirmed, taintState: runTaint)
            } catch {
                outcome = ActionOutcome(succeeded: false, message: "Execution error: \(error.localizedDescription)", snapshotAfter: nil)
            }
            await audit(action, risk: risk, runID: record.id, tainted: tainted,
                        outcome: outcome.succeeded ? "success" : "failure", success: outcome.succeeded)

            // Verify: re-read the screen when the executor did not provide the after-state.
            var after = outcome.snapshotAfter
            if after == nil {
                if settleDelay > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(settleDelay * 1_000_000_000))
                }
                after = try? await observer.snapshot()
            }

            var succeeded = outcome.succeeded
            var message = outcome.message
            if succeeded, action.expectsVisibleChange, let after, Self.sameScreen(snapshot, after) {
                succeeded = false
                message = "No visible change after \(action.agentDescription). \(outcome.message)"
            }

            appendStep(&record, action, risk: risk, succeeded: succeeded, message: message)
            await save(record)
            current = after

            if succeeded {
                failures = 0
            } else if let end = await registerFailure(&record, &failures, &replanned, message) {
                return end
            }
        }
    }

    // MARK: Helpers

    private func makePlan(goal: String, context: String) async throws -> [String] {
        let steps = try await brain.plan(goal: goal, context: context)
        let cleaned = steps
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(Self.maxPlanSteps)
        guard !cleaned.isEmpty else { throw AgentRunnerError.emptyPlan }
        return Array(cleaned)
    }

    /// Counts a failed step. Returns a finished result when the run must end; otherwise the loop continues
    /// (after one re-plan once the budget of consecutive failures is used up).
    private func registerFailure(
        _ record: inout AgentRunRecord,
        _ failures: inout Int,
        _ replanned: inout Bool,
        _ message: String
    ) async -> AgentRunResult? {
        failures += 1
        guard failures >= budget.maxConsecutiveFailures else { return nil }

        if replanned {
            return await finish(&record, .failed, "Giving up after \(failures) consecutive failures: \(message)")
        }

        replanned = true
        failures = 0
        await report(record, .planning, "Re-planning after repeated failures")
        let recent = record.steps.suffix(3).filter { !$0.succeeded }.map { $0.message }
        let replanContext = record.context + "\nPrevious attempts failed:\n" + recent.joined(separator: "\n")
        do {
            record.plan = try await makePlan(goal: record.goal, context: replanContext)
            record.state = .planning
            await save(record)
            return nil
        } catch {
            return await finish(&record, .failed, "Re-planning failed after repeated failures: \(error.localizedDescription)")
        }
    }

    /// Returns the reason the run must stop now, or nil to continue.
    private func haltReason(record: AgentRunRecord, deadline: Date) -> String? {
        if killSwitch.isAborted { return "Stopped by the kill switch." }
        if stopRequested || Task.isCancelled { return "Stopped by the user." }
        if Date() >= deadline { return "Time budget of \(Int(budget.maxDuration)) s used up." }
        if record.steps.count >= budget.maxSteps { return "Step budget of \(budget.maxSteps) used up." }
        return nil
    }

    private func waitWhilePaused(_ record: AgentRunRecord) async {
        guard pauseRequested else { return }
        var announced = false
        while pauseRequested && !stopRequested && !killSwitch.isAborted && !Task.isCancelled {
            if !announced {
                await report(record, .paused, "Paused")
                announced = true
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
    }

    private func gatedRisk(for action: AgentAction, in snapshot: ScreenSnapshot, tainted: Bool) -> ActionRisk {
        var risk = executor.risk(of: action, in: snapshot)
        if case .setText(let id, _) = action, snapshot.elements.first(where: { $0.id == id })?.isSecure == true {
            risk = .forbidden
        }
        if tainted {
            switch action {
            case .runSkill, .runTool, .openURL:
                risk = max(risk, .confirm)
            default:
                break
            }
        }
        return risk
    }

    private func appendStep(_ record: inout AgentRunRecord, _ action: AgentAction, risk: ActionRisk, succeeded: Bool, message: String) {
        let step = AgentStepRecord(index: record.steps.count, action: action, risk: risk, succeeded: succeeded, message: message)
        record.steps.append(step)
        record.updatedAt = Date()
    }

    private func finish(_ record: inout AgentRunRecord, _ state: AgentRunState, _ summary: String) async -> AgentRunResult {
        record.state = state
        record.summary = summary
        record.updatedAt = Date()
        await save(record)
        await human.progress(progressUpdate(record, Self.progressState(state), summary))
        return AgentRunResult(runID: record.id, state: state, summary: summary, steps: record.steps)
    }

    private func report(_ record: AgentRunRecord, _ state: AgentProgress.State, _ message: String) async {
        await human.progress(progressUpdate(record, state, message))
    }

    /// `AgentRunState` and `AgentProgress.State` share raw values; this keeps them aligned.
    private static func progressState(_ state: AgentRunState) -> AgentProgress.State {
        AgentProgress.State(rawValue: state.rawValue) ?? .failed
    }

    private func progressUpdate(_ record: AgentRunRecord, _ state: AgentProgress.State, _ message: String) -> AgentProgress {
        let succeeded = record.steps.filter { $0.succeeded }.count
        let index = record.plan.isEmpty ? 0 : min(succeeded, record.plan.count - 1)
        return AgentProgress(runID: record.id, goal: record.goal, plan: record.plan, currentStep: index, state: state, lastMessage: message)
    }

    private func save(_ record: AgentRunRecord) async {
        do {
            try await journal.save(record)
        } catch {
            NSLog("[AgentRunner] could not journal run %@: %@", record.id.uuidString, "\(error)")
        }
    }

    private func audit(_ action: AgentAction, risk: ActionRisk, runID: UUID, tainted: Bool, outcome: String, success: Bool) async {
        var args = action.auditArguments
        args["origin"] = "agent"
        args["runID"] = runID.uuidString
        args["risk"] = "\(risk)"
        let tier: ToolTier = risk == .safe ? .t1Reversible : .t4ExternalSideEffects
        await auditLog.log(
            tool: "agent.\(action.kindName)",
            args: args,
            tier: tier,
            trustState: tainted ? .untrusted : .trusted,
            success: success,
            outcome: outcome
        )
    }

    /// True when two snapshots show the same screen. The capture time is ignored.
    static func sameScreen(_ a: ScreenSnapshot, _ b: ScreenSnapshot) -> Bool {
        a.appName == b.appName
            && a.windowTitle == b.windowTitle
            && a.visibleText == b.visibleText
            && a.elements == b.elements
    }
}

public enum AgentRunnerError: Error, LocalizedError, Sendable {
    case emptyPlan

    public var errorDescription: String? {
        switch self {
        case .emptyPlan: return "The planner returned no steps."
        }
    }
}
