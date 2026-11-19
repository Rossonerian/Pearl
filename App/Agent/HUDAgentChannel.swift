import AppKit
import PearlCore
import PearlVoice

/// The HUD side of the agent: confirmations use the existing HUD banner, questions use the HUD text input,
/// and progress updates the plan card. Lives on the main actor and is called by `AgentRunner` through `AgentHumanChannel`.
@MainActor
public final class HUDAgentChannel: AgentHumanChannel {
    public static let confirmTimeout: TimeInterval = 60
    public static let answerTimeout: TimeInterval = 120

    private weak var hud: HUDPanel?
    private let plan: AgentPlanModel

    private var pendingConfirm: CheckedContinuation<Bool, Never>?
    private var confirmTimeoutTask: Task<Void, Never>?
    private var pendingAnswer: CheckedContinuation<String?, Never>?
    private var answerTimeoutTask: Task<Void, Never>?

    /// Called after every progress update, once the plan model is updated. The controller decides about the collapsed pill.
    public var onProgress: ((AgentProgress) -> Void)?

    public init(hud: HUDPanel, plan: AgentPlanModel) {
        self.hud = hud
        self.plan = plan

        // Escape in the text input collapses it; that counts as "no answer" for a pending question.
        let previousToggle = hud.hudView.onToggleTextInputRequested
        hud.hudView.onToggleTextInputRequested = { [weak self, weak hud] in
            previousToggle?()
            guard let self, let hud else { return }
            if !hud.hudView.isTextInputExpanded { self.resolveAnswer(nil) }
        }
    }

    /// True while a question waits for the user's typed answer.
    public var isAwaitingAnswer: Bool { pendingAnswer != nil }

    // MARK: - AgentHumanChannel

    public func confirm(_ description: String, risk: ActionRisk) async -> Bool {
        resolveConfirm(false)
        speakIfEnabled("Confirm: \(description)")
        let tier = risk == .forbidden ? "BLOCKED" : "CONFIRM"
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            pendingConfirm = continuation
            hud?.showConfirmation(
                toolName: "Pearl agent",
                prompt: description,
                tier: tier,
                onConfirm: { [weak self] in self?.resolveConfirm(true) },
                onCancel: { [weak self] in self?.resolveConfirm(false) }
            )
            confirmTimeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.confirmTimeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.resolveConfirm(false)
            }
        }
    }

    public func ask(_ question: String) async -> String? {
        resolveAnswer(nil)
        speakIfEnabled(question)
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            pendingAnswer = continuation
            hud?.showPill(text: question, thinking: false)
            if let hud {
                hud.hudView.commandTextField.stringValue = question
                hud.setTextInputExpanded(true)
            }
            answerTimeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.answerTimeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.resolveAnswer(nil)
            }
        }
    }

    public func progress(_ update: AgentProgress) async {
        plan.apply(update)
        onProgress?(update)
    }

    // MARK: - Hooks for the controller and the text-submit path

    /// Delivers typed text to a pending question. Returns false when no question is waiting, so the caller
    /// can route the text elsewhere.
    @discardableResult
    public func deliverAnswer(_ text: String) -> Bool {
        guard pendingAnswer != nil else { return false }
        resolveAnswer(text)
        return true
    }

    /// Resolves a pending confirmation as declined, for example when the run is stopped.
    public func cancelPendingConfirmation() {
        resolveConfirm(false)
    }

    /// Resolves any pending question as unanswered, for example when the run is stopped.
    public func cancelPendingAnswer() {
        resolveAnswer(nil)
    }

    // MARK: - Resolution (each continuation resumes exactly once)

    private func resolveConfirm(_ approved: Bool) {
        confirmTimeoutTask?.cancel()
        confirmTimeoutTask = nil
        guard let continuation = pendingConfirm else { return }
        pendingConfirm = nil
        hud?.dismissConfirmation()
        continuation.resume(returning: approved)
    }

    private func resolveAnswer(_ text: String?) {
        answerTimeoutTask?.cancel()
        answerTimeoutTask = nil
        guard let continuation = pendingAnswer else { return }
        pendingAnswer = nil
        hud?.hudView.commandTextField.stringValue = ""
        hud?.setTextInputExpanded(false)
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        continuation.resume(returning: (trimmed?.isEmpty == false) ? trimmed : nil)
    }

    private func speakIfEnabled(_ text: String) {
        guard VoicePreferences.speakResponses else { return }
        SpeechSynthesizerService.shared.speak(text: text)
    }
}
