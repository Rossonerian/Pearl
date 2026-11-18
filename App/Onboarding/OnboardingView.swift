import SwiftUI
import AppKit
import Observation
import PearlCore

@Observable
public final class OnboardingViewModel {
    public var currentStep = 0
    public var selectedBrain = OnboardingView.BrainChoice.appleOnDevice
    public var pushToTalk = true
    public var apiKey = ""
    /// Live TCC status keyed by permission id (see OnboardingView.permissionRows).
    public var statuses: [String: TCCPermissionState] = [:]

    public init() {}
}

/// SwiftUI Onboarding Flow for Pearl 3.3.0.
/// Guides the user through choosing an execution brain, the global hotkey,
/// and macOS permissions.
public struct OnboardingView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var appearance = PearlAppearance.shared
    public var state = OnboardingViewModel()
    public var onFinish: (() -> Void)?

    /// The global hotkey is fixed in CarbonHotkeyManager; rebinding is not supported yet.
    static let hotkeyLabel = "Ctrl + Opt + Space"
    static let stepCount = 4

    public enum BrainChoice: String, CaseIterable, Identifiable {
        case appleOnDevice = "Apple Silicon Neural Engine"
        case localWeights = "Local Open-Weights (MLX)"
        case cloudBYO = "Cloud Frontier (BYO API Key)"

        public var id: String { rawValue }

        public var description: String {
            switch self {
            case .appleOnDevice:
                return "Private Foundation Models accelerated by Apple Silicon Neural Engine. Zero network calls, zero token cost."
            case .localWeights:
                return "Run quantized open models (Qwen 2.5 1.5B / Llama 3.2 3B) via MLX with complete offline autonomy."
            case .cloudBYO:
                return "Frontier reasoning via Anthropic over direct HTTPS using your personal API key."
            }
        }

        public var badge: String {
            switch self {
            case .appleOnDevice: return "Recommended (Fastest)"
            case .localWeights: return "Offline"
            case .cloudBYO: return "Cloud Escalation"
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
                      description: "Transcribes voice commands.",
                      settingsURL: PermissionProbe.Pane.speechRecognition, requestAction: nil),
        PermissionRow(id: "accessibility", name: "Accessibility",
                      description: "Global hotkey and active window context.",
                      settingsURL: PermissionProbe.Pane.accessibility, requestAction: .accessibility),
        PermissionRow(id: "screen_recording", name: "Screen Recording",
                      description: "Screen text reading and screenshot capture.",
                      settingsURL: PermissionProbe.Pane.screenRecording, requestAction: nil),
        PermissionRow(id: "calendars", name: "Calendars",
                      description: "Check availability and schedule events.",
                      settingsURL: PermissionProbe.Pane.calendars, requestAction: nil),
        PermissionRow(id: "reminders", name: "Reminders",
                      description: "Create and complete Apple Reminders.",
                      settingsURL: PermissionProbe.Pane.reminders, requestAction: nil),
        PermissionRow(id: "automation", name: "Automation (Apple Events)",
                      description: "Control Finder and System Events for workflow automation.",
                      settingsURL: PermissionProbe.Pane.automation, requestAction: .automation),
        PermissionRow(id: "notifications", name: "Notifications",
                      description: "Pearl status alerts.",
                      settingsURL: PermissionProbe.Pane.notifications, requestAction: nil)
    ]

    public init(onFinish: (() -> Void)? = nil) {
        self.onFinish = onFinish
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 12) {
                Image(systemName: "waveform.circle.fill")
                    .resizable()
                    .frame(width: 32, height: 32)
                    .foregroundColor(.accentColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to Pearl 3.3.0")
                        .font(.title2)
                        .fontWeight(.bold)
                    Text("Ultra-low-latency macOS voice assistant for Apple Silicon")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Text("Step \(state.currentStep + 1) of \(Self.stepCount)")
                    .font(.system(.caption, design: .monospaced).monospacedDigit())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.secondary.opacity(0.15))
                    .cornerRadius(6)
            }
            .padding()

            Divider()

            // Step Body
            VStack {
                switch state.currentStep {
                case 0:
                    stepPhilosophyAndBrain
                case 1:
                    stepHotkeyAndAudio
                case 2:
                    stepPermissionsGuide
                case 3:
                    stepVerificationAndFinish
                default:
                    EmptyView()
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            // Footer Navigation
            HStack {
                if state.currentStep > 0 {
                    Button("Back") {
                        navigateStep(-1)
                    }
                    .keyboardShortcut("[", modifiers: .command)
                    .buttonStyle(.glass)
                }

                Spacer()

                if state.currentStep < Self.stepCount - 1 {
                    Button("Continue") {
                        navigateStep(1)
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.glassProminent)
                } else {
                    Button("Launch Pearl") {
                        saveConfiguration()
                        onFinish?()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.glassProminent)
                }
            }
            .padding()
        }
        .frame(width: 580, height: 480)
        .tint(Color(nsColor: appearance.accentColor))
        .onAppear {
            checkPermissions()
        }
    }

    // MARK: - Step 1: Philosophy & Brain
    private var stepPhilosophyAndBrain: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Assistant Architecture")
                    .font(.headline)
                Text("Pearl pairs deterministic local control with switchable tactical personas (**Executive**, **Ultron**, **Jarvis**), strictly bounded permissions, **zero telemetry**, and **zero default cloud tracking**.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }

            Divider()

            Text("Choose Your Primary Brain:")
                .font(.headline)

            ForEach(BrainChoice.allCases) { choice in
                Button {
                    state.selectedBrain = choice
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: state.selectedBrain == choice ? "largecircle.fill.circle" : "circle")
                            .foregroundColor(state.selectedBrain == choice ? .accentColor : .secondary)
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
                                    .foregroundColor(.accentColor)
                                    .cornerRadius(4)
                            }
                            Text(choice.description)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(10)
                    .glassEffect(
                        state.selectedBrain == choice
                            ? .regular.tint(Color(nsColor: appearance.accentColor).opacity(0.25))
                            : .identity,
                        in: .rect(cornerRadius: 10)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(choice.rawValue), \(choice.badge)")
                .accessibilityHint(choice.description)
                .accessibilityAddTraits(state.selectedBrain == choice ? [.isSelected] : [])
            }

            if state.selectedBrain == .cloudBYO {
                HStack {
                    Text("Anthropic API Key:")
                        .font(.caption)
                    SecureField("sk-ant-...", text: Binding(get: { state.apiKey }, set: { state.apiKey = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                }
                Text("Stored in the macOS Keychain when you press Launch Pearl.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - Step 2: Hotkey & Audio
    private var stepHotkeyAndAudio: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Hotkey & Voice Trigger")
                .font(.headline)

            VStack(alignment: .leading, spacing: 8) {
                Text("Global Hotkey:")
                    .font(.subheadline)
                    .fontWeight(.medium)
                Text(Self.hotkeyLabel)
                    .font(.system(.body, design: .monospaced))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.secondary.opacity(0.12))
                    .cornerRadius(6)
                Text("Press anywhere across macOS to toggle the lightweight Notch HUD pill. The hotkey cannot be changed yet.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Text("Voice Interaction Mode:")
                    .font(.subheadline)
                    .fontWeight(.medium)

                Toggle("Press Ctrl+Opt+Space, speak, and Pearl answers when you finish.", isOn: Binding(get: { state.pushToTalk }, set: { state.pushToTalk = $0 }))
                    .toggleStyle(.checkbox)

                Text(state.pushToTalk ?
                     "Press Ctrl+Opt+Space once, speak naturally, and Pearl answers when you pause." :
                     "Hands-free mode: Pearl does not need the hotkey to keep listening.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Divider()

            Text("Updates: install new versions via Homebrew (`brew upgrade --cask pearl`).")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    // MARK: - Step 3: Permissions Guide
    private var stepPermissionsGuide: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("System Permissions (TCC)")
                .font(.headline)
            Text("Pearl requests only the minimum macOS permissions it needs. Permissions you skip can be granted later in Settings.")
                .font(.subheadline)
                .foregroundColor(.secondary)

            ScrollView {
                VStack(spacing: 8) {
                    ForEach(Self.permissionRows) { row in
                        permissionRow(row)
                    }
                }
                .padding(.vertical, 2)
            }

            Button("Re-check Permissions") {
                checkPermissions()
            }
            .buttonStyle(.link)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Step 4: Verification & Finish
    private var stepVerificationAndFinish: some View {
        VStack(spacing: 18) {
            Image(systemName: "checkmark.shield.fill")
                .resizable()
                .frame(width: 56, height: 56)
                .foregroundColor(Color(nsColor: appearance.accentColor))
                .accessibilityHidden(true)

            Text("Ready to Deploy")
                .font(.title3)
                .fontWeight(.bold)

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                    Text("Selected Brain: \(state.selectedBrain.rawValue)").font(.subheadline)
                }
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                    Text("Activation Hotkey: \(Self.hotkeyLabel)").font(.subheadline)
                }
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                    Text("Telemetry: 0 third-party trackers, zero default personal data").font(.subheadline)
                }
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                    Text("Safety: Dual-layer Seatbelt sandbox + Tamper-evident audit chain").font(.subheadline)
                }
            }
            .padding()
            .glassEffect(.regular, in: .rect(cornerRadius: 14))

            Text("Press **Launch Pearl** to start the resident daemon. You can reopen this guide anytime from the menu bar status icon.")
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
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
        return HStack {
            Image(systemName: status.symbolName)
                .foregroundColor(status.tintColor)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(row.name).fontWeight(.medium)
                Text(row.description).font(.caption).foregroundColor(.secondary)
            }

            Spacer()

            Text(status.label)
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(status.tintColor)

            if status != .granted {
                if let request = row.requestAction {
                    Button("Request") {
                        performRequest(request)
                    }
                    .buttonStyle(.glass)
                    .font(.caption)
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
        .padding(8)
        .background(Color.secondary.opacity(0.06))
        .cornerRadius(6)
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
                state.statuses["notifications"] = status
            }
        }
    }

    private func saveConfiguration() {
        var config = PearlConfig.load()
        config.pushToTalkDefault = state.pushToTalk
        config.mlxEnabled = (state.selectedBrain == .localWeights)
        config.save()

        let key = state.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if state.selectedBrain == .cloudBYO, !key.isEmpty {
            do {
                try KeychainService.shared.saveKey(key, account: "anthropic")
            } catch {
                NSLog("[Pearl] Failed to save Anthropic API key to Keychain: %@", error.localizedDescription)
            }
        }
        state.apiKey = ""
    }
}
