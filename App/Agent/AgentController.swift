import AppKit
import PearlCore
import PearlTools

/// User settings for agent mode, stored in UserDefaults.
public enum AgentSettings {
    public static let enabledKey = "pearl.agent.enabled"
    public static let maxStepsKey = "pearl.agent.maxSteps"
    public static let defaultMaxSteps = 30
    public static let maxStepsRange = 10...50

    public static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    public static var maxSteps: Int {
        get {
            let stored = UserDefaults.standard.object(forKey: maxStepsKey) as? Int ?? defaultMaxSteps
            return min(max(stored, maxStepsRange.lowerBound), maxStepsRange.upperBound)
        }
        set {
            UserDefaults.standard.set(min(max(newValue, maxStepsRange.lowerBound), maxStepsRange.upperBound), forKey: maxStepsKey)
        }
    }
}

/// Owns the single agent run: starts, pauses, resumes and stops it, and drives the HUD plan card.
/// One run at a time. A second goal asks "Replace the current task?" first.
@MainActor
public final class AgentController {
    /// Set by AppDelegate at launch. Nil when the journal could not be created.
    public private(set) static var shared: AgentController?

    /// Installs the shared controller. Called once by AppDelegate.
    public static func install(_ controller: AgentController) {
        shared = controller
    }

    private let hud: HUDPanel
    private let journal: AgentJournal
    private let plan = AgentPlanModel()
    private let channel: HUDAgentChannel
    private let snapshotter = AccessibilitySnapshotter()

    private var activeRunner: AgentRunner?
    private var runTask: Task<Void, Never>?
    private var activeGoal: String?
    private var isPaused = false
    private(set) var isCollapsed = false
    private var outsideClickMonitor: Any?
    private var pendingReplacementGoal: String?
    private var pendingOffer: AgentRunRecord?

    public init(hud: HUDPanel, journal: AgentJournal) {
        self.hud = hud
        self.journal = journal
        self.channel = HUDAgentChannel(hud: hud, plan: plan)

        channel.onProgress = { [weak self] update in
            self?.handleProgress(update)
        }
        plan.onPauseToggle = { [weak self] in self?.togglePause() }
        plan.onStop = { [weak self] in self?.stop() }
        plan.onEscape = { [weak self] in self?.requestStopWithConfirmation() }

        // The menu bar "Stop agent" item posts this notification.
        stopRequestObserver = NotificationCenter.default.addObserver(
            forName: .pearlAgentStopRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stop()
            }
        }
    }

    private var stopRequestObserver: NSObjectProtocol?

    // MARK: - State

    /// True while a run is in progress (including paused and waiting for the user).
    public var isRunning: Bool { runTask != nil }

    /// Short status line for the IPC and CLI `agent status` command.
    public var statusDescription: String {
        guard let goal = activeGoal, isRunning else {
            return "idle"
        }
        let state = isPaused ? "paused" : plan.state.rawValue
        return "running: \(goal) (\(state), \(plan.stepLabel))"
    }

    // MARK: - Starting

    /// Starts a new run, or asks to replace the current one. Returns a short message for the caller.
    @discardableResult
    public func start(goal rawGoal: String) -> String {
        let goal = rawGoal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goal.isEmpty else { return "Give the agent a goal first." }
        guard AgentSettings.isEnabled else { return "Agent mode is turned off in Settings." }

        guard PermissionProbe.accessibility() == .granted else {
            _ = PermissionProbe.requestAccessibility()
            hud.showPill(text: "Accessibility permission needed for agent tasks", thinking: false)
            hud.scheduleAutoLeave(after: 6.0, dismissOnAppSwitch: false)
            return "Accessibility permission is needed. Enable Pearl in System Settings > Privacy & Security > Accessibility."
        }

        if isRunning {
            askToReplace(with: goal)
            return "A task is already running. Asked whether to replace it."
        }

        begin(AgentRunRecord(goal: goal, startedAt: Date()), resumed: false)
        return "Started: \(goal)"
    }

    private func askToReplace(with goal: String) {
        let current = activeGoal ?? "the current task"
        pendingReplacementGoal = goal
        // Decline any step the runner is waiting on, so the banner is not overwritten by a stale prompt.
        channel.cancelPendingConfirmation()
        channel.cancelPendingAnswer()
        hud.showConfirmation(
            toolName: "Pearl agent",
            prompt: "Replace the current task? \"\(current)\" will stop; new goal: \(goal)",
            tier: "REPLACE",
            onConfirm: { [weak self] in
                guard let self else { return }
                self.stopForReplacement()
            },
            onCancel: { [weak self] in
                self?.pendingReplacementGoal = nil
            }
        )
    }

    private func stopForReplacement() {
        guard isRunning else {
            if let next = pendingReplacementGoal {
                pendingReplacementGoal = nil
                start(goal: next)
            }
            return
        }
        stop()
    }

    private func begin(_ record: AgentRunRecord, resumed: Bool) {
        // A task the user starts or resumes re-arms the runner after an earlier kill switch.
        KillSwitch.shared.reset()

        activeGoal = record.goal
        isPaused = false
        isCollapsed = false
        plan.goal = record.goal
        plan.steps = record.plan
        plan.currentIndex = 0
        plan.state = .planning
        plan.lastMessage = resumed ? "Resuming" : "Planning"

        var budget = AgentBudget()
        budget.maxSteps = AgentSettings.maxSteps
        let skills = AgentSkillCatalog.shared
        let runner = AgentRunner(
            brain: AppleFMAgentBrain(skills: skills.hints),
            observer: snapshotter,
            executor: ComputerUseExecutor(
                observer: snapshotter,
                skillRunner: skills,
                skillRisk: { name in
                    AgentSkillCatalog.shared.hasSkill(name) ? AgentSkillCatalog.shared.risk(of: name) : nil
                }
            ),
            human: channel,
            budget: budget,
            journal: journal
        )
        activeRunner = runner

        hud.showAgentPlanCard()
        hud.setVoicePhase(.thinking)
        installOutsideClickMonitor()

        runTask = Task { [weak self] in
            let result: AgentRunResult
            if resumed {
                result = await runner.continueRun(record)
            } else {
                result = await runner.run(goal: record.goal, context: record.context)
            }
            self?.finish(result)
        }
    }

    // MARK: - Pause, resume, stop

    public func pause() {
        guard isRunning, !isPaused, let runner = activeRunner else { return }
        isPaused = true
        plan.state = .paused
        Task { await runner.pause() }
    }

    public func resume() {
        guard isRunning, let runner = activeRunner else { return }
        isPaused = false
        if plan.state == .paused { plan.state = .acting }
        Task { await runner.resume() }
    }

    func togglePause() {
        if isPaused { resume() } else { pause() }
    }

    /// Stops the active run before its next step. A step already executing finishes first.
    public func stop() {
        guard isRunning, let runner = activeRunner else { return }
        channel.cancelPendingConfirmation()
        channel.cancelPendingAnswer()
        plan.lastMessage = "Stopping..."
        Task { await runner.stop() }
    }

    /// Escape on the plan card: asks first, then stops.
    func requestStopWithConfirmation() {
        guard isRunning else { return }
        Task { [weak self] in
            guard let self else { return }
            let approved = await self.channel.confirm("Stop the task?", risk: .confirm)
            if approved { self.stop() }
        }
    }

    /// Ctrl+Opt+. The global kill switch: trips KillSwitch, stops the run and confirms on the HUD.
    public func emergencyStop() {
        KillSwitch.shared.trigger(reason: "Ctrl+Opt+. pressed")
        stop()
        DispatchQueue.main.async { [weak self] in
            self?.hud.showPill(text: "Stopped", thinking: false)
            self?.hud.scheduleAutoLeave(after: 2.0, dismissOnAppSwitch: true)
        }
    }

    // MARK: - Typed answers

    /// Delivers typed text to a pending question from the agent. Returns false when no question is waiting.
    public func deliverTypedAnswer(_ text: String) -> Bool {
        channel.deliverAnswer(text)
    }

    // MARK: - Collapse and expand

    /// Collapses the plan card into the "Pearl is working" pill.
    private func collapse() {
        guard isRunning, !isCollapsed else { return }
        isCollapsed = true
        hud.hideAgentPlanCard()
        hud.showPill(text: workingPillText(), thinking: plan.state == .planning)
        hud.cancelAutoLeave()
    }

    /// Hotkey while a run is active: collapses the card to the pill, or reopens it.
    public func toggleCollapsed() {
        if isCollapsed { expand() } else { collapse() }
    }

    /// Reopens the plan card (the hotkey calls this while a run is collapsed).
    public func expand() {
        guard isRunning, isCollapsed else { return }
        isCollapsed = false
        hud.showAgentPlanCard()
    }

    private func workingPillText() -> String {
        "Pearl is working… (\(plan.stepLabel))"
    }

    private func installOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                self?.handleOutsideClick(at: NSEvent.mouseLocation)
            }
        }
    }

    private func removeOutsideClickMonitor() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
    }

    private func handleOutsideClick(at point: NSPoint) {
        guard isRunning, !isCollapsed, hud.isAgentPlanCardShown else { return }
        guard !hud.frame.insetBy(dx: -4, dy: -4).contains(point) else { return }
        collapse()
    }

    // MARK: - Progress and completion

    private func handleProgress(_ update: AgentProgress) {
        switch update.state {
        case .planning: hud.setVoicePhase(.thinking)
        case .acting: hud.setVoicePhase(.speaking)
        default: break
        }

        if isCollapsed {
            // Never overwrite a banner or the text input that is waiting for the user.
            guard !hud.hasPendingConfirmation, !channel.isAwaitingAnswer, !update.state.isTerminalForHUD else { return }
            hud.showPill(text: workingPillText(), thinking: update.state == .planning)
        } else {
            hud.refreshAgentPlanCard()
        }
    }

    private func finish(_ result: AgentRunResult) {
        runTask = nil
        activeRunner = nil
        activeGoal = nil
        isPaused = false
        removeOutsideClickMonitor()

        let title: String
        switch result.state {
        case .done: title = "Done"
        case .stopped: title = "Stopped"
        default: title = "Couldn't finish"
        }
        plan.state = result.state == .done ? .done : (result.state == .stopped ? .stopped : .failed)
        plan.lastMessage = result.summary

        if isCollapsed {
            isCollapsed = false
        }
        hud.hideAgentPlanCard()
        hud.setVoicePhase(.idle)
        hud.showPill(text: "\(title): \(result.summary)", thinking: false)
        hud.scheduleAutoLeave(after: 8.0, dismissOnAppSwitch: true)

        if let next = pendingReplacementGoal {
            pendingReplacementGoal = nil
            start(goal: next)
        }
    }

    // MARK: - Unfinished runs

    /// Runs that were interrupted (for example by a restart), newest first.
    public func unfinishedRuns() async -> [AgentRunRecord] {
        let runs = (try? await journal.loadUnfinished()) ?? []
        return Array(runs.reversed())
    }

    /// Resumes a stored run by id, from the Settings list or the launch offer.
    public func resume(runID: UUID) async -> String {
        guard !isRunning else { return "A task is already running." }
        guard PermissionProbe.accessibility() == .granted else {
            return "Accessibility permission is needed to resume agent tasks."
        }
        guard let record = try? await journal.load(id: runID), !record.isFinished else {
            return "That run is no longer unfinished."
        }
        begin(record, resumed: true)
        return "Resuming: \(record.goal)"
    }

    /// Marks a stored run as discarded so it is no longer offered.
    public func discard(runID: UUID) async -> String {
        do {
            try await journal.markFinished(id: runID, state: .stopped, summary: "Discarded by the user")
            return "Discarded."
        } catch {
            return "Could not discard: \(error.localizedDescription)"
        }
    }

    /// On launch: offers the most recent unfinished run in the HUD. Never resumes it automatically.
    public func offerUnfinishedRunOnLaunch() async {
        guard !isRunning, pendingOffer == nil else { return }
        let runs = await unfinishedRuns()
        guard let run = runs.first, !hud.hasPendingConfirmation else { return }
        pendingOffer = run
        hud.showConfirmation(
            toolName: "Unfinished task",
            prompt: "Resume: \(run.goal)?",
            tier: "AGENT",
            onConfirm: { [weak self] in
                guard let self, let offer = self.pendingOffer else { return }
                self.pendingOffer = nil
                Task { _ = await self.resume(runID: offer.id) }
            },
            onCancel: { [weak self] in
                self?.pendingOffer = nil
            }
        )
    }
}

private extension AgentProgress.State {
    var isTerminalForHUD: Bool {
        self == .done || self == .failed || self == .stopped
    }
}
