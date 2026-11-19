import SwiftUI
import PearlCore

/// Live state of the current agent run, shown by `AgentPlanCardView`. Updated only on the main actor.
@MainActor
public final class AgentPlanModel: ObservableObject {
    @Published public var goal: String = ""
    @Published public var steps: [String] = []
    @Published public var currentIndex: Int = 0
    @Published public var state: AgentProgress.State = .planning
    @Published public var lastMessage: String = ""

    /// Pause or resume the active run.
    public var onPauseToggle: (() -> Void)?
    /// Stop the active run after the user confirms.
    public var onStop: (() -> Void)?
    /// Escape while the card has focus: ask before stopping.
    public var onEscape: (() -> Void)?

    public init() {}

    public var isPaused: Bool { state == .paused }

    public var isFinished: Bool {
        state == .done || state == .failed || state == .stopped
    }

    /// Step number shown in the collapsed pill, for example "step 3/7".
    public var stepLabel: String {
        guard !steps.isEmpty else { return "planning" }
        return "step \(min(currentIndex + 1, steps.count))/\(steps.count)"
    }

    /// Copies a runner progress update into the model.
    public func apply(_ update: AgentProgress) {
        goal = update.goal
        steps = update.plan
        currentIndex = update.currentStep
        state = update.state
        lastMessage = update.lastMessage
    }

    public enum StepVisual: Equatable { case done, current, failed, pending }

    public func visual(forStep index: Int) -> StepVisual {
        if state == .done { return .done }
        if index < currentIndex { return .done }
        if index == currentIndex {
            return (state == .failed || state == .stopped) ? .failed : .current
        }
        return .pending
    }
}

/// Plan card below the HUD capsule: goal, numbered steps with state icons, last message, Pause/Resume and Stop.
/// The orb pulses in thinking style while planning and in speaking style while acting. Reduce Motion stops the pulse.
public struct AgentPlanCardView: View {
    @ObservedObject var model: AgentPlanModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @State private var pulse = false

    public init(model: AgentPlanModel) {
        self.model = model
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                orb
                Text(model.goal)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .accessibilityLabel("Agent goal: \(model.goal)")
                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(model.steps.enumerated()), id: \.offset) { index, step in
                    stepRow(index: index, text: step)
                }
            }

            if !model.lastMessage.isEmpty {
                Text(model.lastMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .accessibilityLabel("Last message: \(model.lastMessage)")
            }

            HStack(spacing: 8) {
                if !model.isFinished {
                    Button(model.isPaused ? "Resume" : "Pause") {
                        model.onPauseToggle?()
                    }
                    .accessibilityLabel(model.isPaused ? "Resume Pearl's task" : "Pause Pearl's task")
                }
                if !model.isFinished {
                    Button("Stop", role: .destructive) {
                        model.onStop?()
                    }
                    .accessibilityLabel("Stop Pearl's task")
                }
                Spacer(minLength: 0)
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .focusable()
        .focused($focused)
        .onKeyPress(.escape) {
            guard !model.isFinished else { return .ignored }
            model.onEscape?()
            return .handled
        }
        .onAppear { startPulse() }
        .onChange(of: model.state) { _, _ in startPulse() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Pearl agent plan")
    }

    // MARK: Orb

    private var orb: some View {
        let acting = model.state == .acting
        let thinking = model.state == .planning || model.state == .waitingForUser
        let color: Color = acting ? .cyan : (thinking ? .purple : .gray)
        return Circle()
            .fill(RadialGradient(colors: [color.opacity(0.95), color.opacity(0.25)], center: .center, startRadius: 1, endRadius: 12))
            .frame(width: 18, height: 18)
            .scaleEffect(reduceMotion || model.isFinished ? 1.0 : (pulse ? (acting ? 1.18 : 1.08) : 0.92))
            .accessibilityHidden(true)
    }

    private func startPulse() {
        guard !reduceMotion, !model.isFinished, model.state != .paused else {
            pulse = false
            return
        }
        let duration = model.state == .acting ? 0.45 : 1.1
        withAnimation(.easeInOut(duration: duration).repeatForever(autoreverses: true)) {
            pulse = true
        }
    }

    // MARK: Steps

    @ViewBuilder
    private func stepRow(index: Int, text: String) -> some View {
        let visual = model.visual(forStep: index)
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            stepIcon(visual)
                .frame(width: 14)
            Text("\(index + 1). \(text)")
                .font(.system(size: 12, weight: visual == .current ? .semibold : .regular))
                .foregroundStyle(visual == .pending ? Color.secondary : Color.primary)
                .strikethrough(visual == .failed, color: .red)
                .lineLimit(2)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(index + 1) of \(model.steps.count): \(text), \(accessibleState(visual))")
    }

    @ViewBuilder
    private func stepIcon(_ visual: AgentPlanModel.StepVisual) -> some View {
        switch visual {
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.system(size: 11))
        case .current:
            if model.isPaused {
                Image(systemName: "pause.circle.fill").foregroundStyle(.orange).font(.system(size: 11))
            } else {
                ProgressView().controlSize(.mini)
            }
        case .failed:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red).font(.system(size: 11))
        case .pending:
            Image(systemName: "circle").foregroundStyle(.secondary).font(.system(size: 9))
        }
    }

    private func accessibleState(_ visual: AgentPlanModel.StepVisual) -> String {
        switch visual {
        case .done: return "done"
        case .current: return model.isPaused ? "paused" : "in progress"
        case .failed: return "failed"
        case .pending: return "pending"
        }
    }
}
