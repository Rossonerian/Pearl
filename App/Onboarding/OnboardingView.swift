import SwiftUI
import AppKit
import Observation
import PearlCore

public extension Notification.Name {
    /// Posted when the onboarding window closes. The app delegate saves pending choices before or after posting it.
    static let pearlOnboardingClosed = Notification.Name("pearl.onboarding.closed")
}

@Observable
public final class OnboardingViewModel {
    /// Shared instance, so the window and the app delegate save the same pending choices.
    public static let shared = OnboardingViewModel()

    public var currentStep = 0
    public var selectedBrain = OnboardingView.BrainChoice.appleOnDevice {
        didSet { hasUnsavedChanges = true }
    }
    public var pushToTalk = true {
        didSet { hasUnsavedChanges = true }
    }
    public var apiKey = "" {
        didSet { hasUnsavedChanges = true }
    }
    /// Writes straight to the Voice preference, so the choice applies even if the window closes early.
    public var speakAnswers = VoicePreferences.speakResponsesPreference
    /// Live TCC status keyed by permission id (see OnboardingView.permissionRows).
    public var statuses: [String: TCCPermissionState] = [:]
    public private(set) var hasStoredAnthropicKey = false

    private var hasUnsavedChanges = false

    public init() {}

    /// Launch needs an API key only for the cloud brain, either typed now or already in the Keychain.
    public var canLaunch: Bool {
        guard selectedBrain == .cloudBYO else { return true }
        return !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasStoredAnthropicKey
    }

    public func refreshStoredKeyStatus() {
        let stored = try? KeychainService.shared.loadKey(account: "anthropic")
        hasStoredAnthropicKey = !(stored ?? "").isEmpty
    }

    /// Saves the brain, push-to-talk default and any typed API key. Does nothing when nothing changed.
    /// Safe to call on Launch, on window close, and more than once.
    public func saveIfNeeded() {
        guard hasUnsavedChanges else { return }

        var config = PearlConfig.load()
        config.pushToTalkDefault = pushToTalk
        config.mlxEnabled = (selectedBrain == .localWeights)
        config.save()

        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if selectedBrain == .cloudBYO, !key.isEmpty {
            do {
                try KeychainService.shared.saveKey(key, account: "anthropic")
            } catch {
                NSLog("[Pearl] Failed to save Anthropic API key to Keychain: %@", error.localizedDescription)
            }
        }
        apiKey = ""
        hasUnsavedChanges = false
        refreshStoredKeyStatus()
    }
}

/// SwiftUI onboarding flow for Pearl.
/// Guides the user through choosing an execution brain, the global hotkey, macOS permissions, and the optional neural voice.
public struct OnboardingView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var appearance = PearlAppearance.shared
    public var state = OnboardingViewModel.shared
    public var onFinish: (() -> Void)?

    /// The global hotkey is fixed in CarbonHotkeyManager; rebinding is not supported yet.
    static let hotkeyLabel = "Control + Option + Space"
    static let stepCount = 5

    public enum BrainChoice: String, CaseIterable, Identifiable {
        case appleOnDevice = "Apple Silicon Neural Engine"
        case localWeights = "Local Open Weights (MLX)"
        case cloudBYO = "Cloud Frontier (Your API Key)"

        public var id: String { rawValue }

        public var description: String {
            switch self {
            case .appleOnDevice:
                return "Private Foundation Models accelerated by the Apple Silicon Neural Engine. No network calls, no token cost."
            case .localWeights:
                return "Runs quantized open models (Qwen 2.5 1.5B or Llama 3.2 3B) with MLX, fully offline."
            case .cloudBYO:
                return "Frontier reasoning through Anthropic over HTTPS, using your own API key."
            }
        }

        public var badge: String {
            switch self {
            case .appleOnDevice: return "Recommended"
            case .localWeights: return "Offline"
            case .cloudBYO: return "Cloud"
            }
        }
    }

    /// One row in the permissions step. `settingsURL` opens the matching System Settings pane.
    struct PermissionRow: Identifiable {
        let id: String
        let name: String
        let description: String
        let settingsURL: String
        /// Offers an in-app request button in addition to "Open Settings".
        let requestAction: RequestAction?

        enum RequestAction { case accessibility, automation }
    }

    static let permissionRows: [PermissionRow] = [
        PermissionRow(id: "microphone", name: "Microphone",
                      description: "Required for push-to-talk voice input.",
                      settingsURL: PermissionProbe.Pane.microphone, requestAction: nil),
        PermissionRow(id: "speech_recognition", name: "Speech Recognition",
                      description: "Transcribes your spoken requests on this Mac.",
                      settingsURL: PermissionProbe.Pane.speechRecognition, requestAction: nil),
        PermissionRow(id: "accessibility", name: "Accessibility",
                      description: "Lets Pearl operate apps for you during agent tasks, such as clicking and typing.",
                      settingsURL: PermissionProbe.Pane.accessibility, requestAction: .accessibility),
        PermissionRow(id: "screen_recording", name: "Screen Recording",
                      description: "Reads on-screen text and captures screenshots when you ask.",
                      settingsURL: PermissionProbe.Pane.screenRecording, requestAction: nil),
        PermissionRow(id: "calendars", name: "Calendars",
                      description: "Checks availability and schedules events.",
                      settingsURL: PermissionProbe.Pane.calendars, requestAction: nil),
        PermissionRow(id: "reminders", name: "Reminders",
                      description: "Creates and completes Apple Reminders.",
                      settingsURL: PermissionProbe.Pane.reminders, requestAction: nil),
        PermissionRow(id: "automation", name: "Automation (Apple Events)",
                      description: "Controls Finder and System Events for workflow automation.",
                      settingsURL: PermissionProbe.Pane.automation, requestAction: .automation),
        PermissionRow(id: "notifications", name: "Notifications",
                      description: "Status alerts from Pearl.",
                      settingsURL: PermissionProbe.Pane.notifications, requestAction: nil)
    ]

    public init(onFinish: (() -> Void)? = nil) {
        self.onFinish = onFinish
    }

    public var body: some View {
        VStack(spacing: 0) {
            header

            Divider()

            ScrollView {
                stepBody
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }

            Divider()

            footer
        }
        .frame(minWidth: 620, idealWidth: 620, minHeight: 540, idealHeight: 540)
        .tint(Color(nsColor: appearance.accentColor))
        .dynamicTypeSize(appearance.textScale.dynamicTypeSize)
        .onAppear {
            checkPermissions()
            state.refreshStoredKeyStatus()
        }
        .onDisappear {
            state.saveIfNeeded()
        }
    }

    // MARK: - Chrome

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform.circle.fill")
                .resizable()
                .frame(width: 32, height: 32)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Welcome to Pearl \(PearlConfig.currentVersion)")
                    .font(.title2)
                    .fontWeight(.bold)
                Text("A private voice assistant for your Mac")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text("Step \(state.currentStep + 1) of \(Self.stepCount)")
                .font(.system(.caption, design: .monospaced).monospacedDigit())
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.secondary.opacity(0.15))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel("Step \(state.currentStep + 1) of \(Self.stepCount)")
        }
        .padding()
    }

    private var footer: some View {
        HStack(alignment: .center) {
            if state.currentStep > 0 {
                Button("Back") {
                    navigateStep(-1)
                }
                .keyboardShortcut("[", modifiers: .command)
                .buttonStyle(.bordered)
            }

            Spacer()

            if state.currentStep < Self.stepCount - 1 {
                Button("Continue") {
                    navigateStep(1)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.glassProminent)
            } else {
                VStack(alignment: .trailing, spacing: 4) {
                    if !state.canLaunch {
                        Text("Add your Anthropic API key on the first step, or choose another brain, to continue.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                            .accessibilityLabel("Launch is disabled until an Anthropic API key is added or another brain is chosen.")
                    }
                    Button("Launch Pearl") {
                        state.saveIfNeeded()
                        onFinish?()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.glassProminent)
                    .disabled(!state.canLaunch)
                }
            }
        }
        .padding()
    }

    @ViewBuilder
    private var stepBody: some View {
        switch state.currentStep {
        case 0: stepBrain
        case 1: stepHotkeyAndAudio
        case 2: stepPermissionsGuide
        case 3: stepVoice
        default: stepFinish
        }
    }

    // MARK: - Step 1: Brain

    private var stepBrain: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("How Pearl thinks")
                    .font(.headline)
                Text("Pearl pairs fast local control with switchable personas (Executive, Ultron, Jarvis), tightly bounded permissions, and no telemetry.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Divider()

            Text("Choose your primary brain")
                .font(.headline)

            ForEach(BrainChoice.allCases) { choice in
                brainRow(choice)
            }

            if state.selectedBrain == .cloudBYO {
                VStack(alignment: .leading, spacing: 6) {
                    SecureField("Anthropic API key (sk-ant-…)", text: Binding(get: { state.apiKey }, set: { state.apiKey = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Anthropic API key")
                    Text("Stored in the macOS Keychain when you press Launch Pearl or close this window.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if state.hasStoredAnthropicKey && state.apiKey.isEmpty {
                        Label("A key is already saved in the Keychain.", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }
            }
        }
    }

    private func brainRow(_ choice: BrainChoice) -> some View {
        let isSelected = state.selectedBrain == choice
        return Button {
            state.selectedBrain = choice
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .padding(.top, 2)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(choice.rawValue)
                            .fontWeight(.medium)
                        Spacer()
                        Text(choice.badge)
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.15))
                            .foregroundStyle(.tint)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    Text(choice.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.6) : Color.clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(choice.rawValue), \(choice.badge)")
        .accessibilityHint(choice.description)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }

    // MARK: - Step 2: Hotkey & Audio

    private var stepHotkeyAndAudio: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Hotkey & voice input")
                .font(.headline)

            VStack(alignment: .leading, spacing: 8) {
                Text("Global hotkey")
                    .font(.subheadline)
                    .fontWeight(.medium)
                Text(Self.hotkeyLabel)
                    .font(.system(.body, design: .monospaced))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.secondary.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .accessibilityLabel("Global hotkey, \(Self.hotkeyLabel)")
                Text("Press it from any app to open Pearl's HUD. The hotkey cannot be changed yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Text("Voice input mode")
                    .font(.subheadline)
                    .fontWeight(.medium)

                Toggle("Press the hotkey, speak, and Pearl answers when you pause", isOn: Binding(get: { state.pushToTalk }, set: { state.pushToTalk = $0 }))
                    .toggleStyle(.checkbox)

                Text(state.pushToTalk
                     ? "Press the hotkey once, speak naturally, and Pearl answers when you pause."
                     : "Hands-free: Pearl keeps listening without the hotkey.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            Text("Updates: install new versions with Homebrew (brew upgrade --cask pearl).")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Step 3: Permissions

    private var stepPermissionsGuide: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("System permissions")
                .font(.headline)
            Text("Pearl requests only the macOS permissions it needs. Skip any you do not want now and grant them later in Settings.")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            VStack(spacing: 8) {
                ForEach(Self.permissionRows) { row in
                    permissionRow(row)
                }
            }

            Button("Re-check Permissions") {
                checkPermissions()
            }
            .buttonStyle(.link)
        }
    }

    // MARK: - Step 4: Voice

    private var stepVoice: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Voice")
                .font(.headline)
            Text("Pearl speaks with a built-in system voice by default. A neural voice sounds more natural and runs entirely on this Mac. It is optional.")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            NeuralVoiceInstallCard()
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.06)))

            Toggle("Speak answers aloud", isOn: Binding(
                get: { state.speakAnswers },
                set: { newValue in
                    state.speakAnswers = newValue
                    VoicePreferences.speakResponsesPreference = newValue
                }
            ))

            Text("You can skip this step and change voices later in Settings › Voice.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Step 5: Finish

    private var stepFinish: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(systemName: "checkmark.shield.fill")
                    .resizable()
                    .frame(width: 44, height: 44)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Ready to launch")
                        .font(.title3)
                        .fontWeight(.bold)
                    Text("Review your choices, then launch Pearl.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                summaryRow("Brain: \(state.selectedBrain.rawValue)")
                summaryRow("Hotkey: \(Self.hotkeyLabel)")
                summaryRow("Voice: \(VoicePreferences.engine == .neural ? "Neural, on this Mac" : "System voice")")
                summaryRow("No telemetry or analytics. Actions are logged in a tamper-evident audit trail.")
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: 14))

            Text("Press **Launch Pearl** to start. You can reopen this guide anytime from the menu bar.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func summaryRow(_ text: String) -> some View {
        Label {
            Text(text).font(.subheadline)
        } icon: {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        }
    }

    // MARK: - Helpers

    private func navigateStep(_ delta: Int) {
        let target = max(0, min(Self.stepCount - 1, state.currentStep + delta))
        if reduceMotion {
            state.currentStep = target
        } else {
            withAnimation(.easeInOut(duration: 0.18)) {
                state.currentStep = target
            }
        }
    }

    private func permissionRow(_ row: PermissionRow) -> some View {
        let status = state.statuses[row.id] ?? .notDetermined
        return HStack(alignment: .top) {
            Image(systemName: status.symbolName)
                .foregroundStyle(status.tintColor)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(row.name).fontWeight(.medium)
                Text(row.description).font(.caption).foregroundStyle(.secondary)
            }

            Spacer()

            Text(status.label)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(status.tintColor)

            if status != .granted {
                VStack(alignment: .trailing, spacing: 4) {
                    if let request = row.requestAction {
                        Button("Request") {
                            performRequest(request)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel("Request \(row.name) permission")
                    }
                    Button("Open Settings") {
                        if let url = URL(string: row.settingsURL) {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    .accessibilityLabel("Open \(row.name) in System Settings")
                }
            }
        }
        .padding(8)
        .background(Color.secondary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
    }

    private func performRequest(_ action: PermissionRow.RequestAction) {
        switch action {
        case .accessibility:
            PermissionProbe.requestAccessibility()
        case .automation:
            state.statuses["automation"] = PermissionProbe.automation(prompt: true)
        }
        checkPermissions()
    }

    private func checkPermissions() {
        state.statuses["microphone"] = PermissionProbe.microphone()
        state.statuses["speech_recognition"] = PermissionProbe.speechRecognition()
        state.statuses["accessibility"] = PermissionProbe.accessibility()
        state.statuses["screen_recording"] = PermissionProbe.screenRecording()
        state.statuses["calendars"] = PermissionProbe.calendars()
        state.statuses["reminders"] = PermissionProbe.reminders()
        state.statuses["automation"] = PermissionProbe.automation(prompt: false)
        PermissionProbe.notifications { status in
            Task { @MainActor in
                OnboardingViewModel.shared.statuses["notifications"] = status
            }
        }
    }
}
