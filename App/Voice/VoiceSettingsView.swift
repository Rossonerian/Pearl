import AppKit
import Combine
import PearlVoice
import SwiftUI

/// The Voice tab of Settings: reply engine, neural voice installation, voice pickers and sound options.
struct VoiceSettingsView: View {
    @State private var engine: TTSEngineKind = VoicePreferences.engine
    @State private var neuralVoice: String = VoicePreferences.neuralVoiceIdentifier
    @State private var neuralSpeed: Double = VoicePreferences.neuralSpeed
    @State private var neuralInstalled = NeuralTTSEngine.isInstalled
    @State private var systemVoice: String = VoicePreferences.preferredVoiceIdentifier ?? ""
    @State private var systemVoices: [VoiceInfo] = []
    @State private var cuesEnabled: Bool = VoicePreferences.cuesEnabled
    @State private var speakResponses: Bool = VoicePreferences.speakResponses
    @State private var copyNotice = ""

    /// Re-checks installation while the Voice tab is open, so the status updates once the installer finishes.
    private let installWatch = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            engineSection

            if engine == .neural {
                neuralSection
            } else {
                systemSection
            }

            Section(header: Label("Sound & Replies", systemImage: "speaker.wave.2")) {
                Toggle("Sound cues", isOn: $cuesEnabled)
                    .onChange(of: cuesEnabled) { _, newValue in
                        VoicePreferences.cuesEnabled = newValue
                    }
                Text("A soft tone when Pearl starts and stops listening.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Toggle("Speak responses", isOn: $speakResponses)
                    .onChange(of: speakResponses) { _, newValue in
                        VoicePreferences.speakResponses = newValue
                    }
                Text("Voice questions are answered aloud as the reply is written.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: refresh)
        .onReceive(installWatch) { _ in
            if !neuralInstalled {
                neuralInstalled = NeuralTTSEngine.isInstalled
            }
        }
    }

    // MARK: - Engine

    private var engineSection: some View {
        Section(header: Label("Voice engine", systemImage: "waveform")) {
            Picker("Engine", selection: Binding(
                get: { engine },
                set: { newValue in
                    engine = newValue
                    VoicePreferences.engine = newValue
                }
            )) {
                Text("Neural (Kokoro, on this Mac)").tag(TTSEngineKind.neural)
                Text("System voices").tag(TTSEngineKind.system)
            }

            LabeledContent("Neural voice status") {
                Text(neuralInstalled ? "Installed" : "Not installed")
                    .foregroundColor(neuralInstalled ? .green : .orange)
            }

            if !neuralInstalled {
                Text(engine == .neural
                     ? "Pearl uses a system voice until the neural voice is installed."
                     : "Neural voices sound more natural and run entirely on this Mac.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                installInstructions
            }
        }
    }

    private var installInstructions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("One-time setup, about 350 MB. Run this command in Terminal:")
                .font(.caption)
                .foregroundColor(.secondary)

            if let command = NeuralTTSEngine.installCommand {
                Text(command)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.12)))

                HStack {
                    Button("Copy Command") {
                        copyToPasteboard(command)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    if !copyNotice.isEmpty {
                        Text(copyNotice)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                }
            } else {
                Text("The voice installer was not found in this build. Run scripts/install_voice.sh from the Pearl source repository.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Neural

    private var neuralSection: some View {
        Section(header: Label("Neural voice", systemImage: "person.wave.2")) {
            Picker("Voice", selection: $neuralVoice) {
                ForEach(NeuralTTSEngine.voices) { voice in
                    Text(Self.neuralLabel(voice)).tag(voice.id)
                }
            }
            .onChange(of: neuralVoice) { _, newValue in
                VoicePreferences.neuralVoiceIdentifier = newValue
            }

            LabeledContent("Speaking rate") {
                HStack {
                    Slider(value: $neuralSpeed, in: 0.8...1.4, step: 0.05)
                        .frame(width: 180)
                    Text(String(format: "%.2fx", neuralSpeed))
                        .monospacedDigit()
                        .frame(width: 48, alignment: .trailing)
                }
            }
            .onChange(of: neuralSpeed) { _, newValue in
                VoicePreferences.neuralSpeed = newValue
            }

            HStack {
                Button("Preview Voice") {
                    SpeechSynthesizerService.shared.preview(voiceID: neuralVoice)
                }
                .buttonStyle(.glass)
                .disabled(!neuralInstalled)
                Spacer()
            }

            Text("Runs fully on this Mac after the one-time download. Nothing you say or hear leaves the device.")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    // MARK: - System

    private var systemSection: some View {
        Section(header: Label("System voice", systemImage: "waveform")) {
            Picker("Voice", selection: $systemVoice) {
                Text("Automatic (best installed)").tag("")
                ForEach(systemVoices) { voice in
                    Text("\(voice.name) · \(Self.voiceQualityLabel(voice.quality))").tag(voice.id)
                }
            }
            .disabled(systemVoices.isEmpty)
            .onChange(of: systemVoice) { _, newValue in
                VoicePreferences.preferredVoiceIdentifier = newValue.isEmpty ? nil : newValue
            }

            HStack {
                Button("Preview Voice") {
                    let id = systemVoice.isEmpty ? (systemVoices.first?.id ?? "") : systemVoice
                    if !id.isEmpty {
                        SpeechSynthesizerService.shared.preview(voiceID: id)
                    }
                }
                .buttonStyle(.glass)
                .disabled(systemVoices.isEmpty)
                Spacer()
            }

            if !hasEnhancedVoice {
                Text(SpeechSynthesizerService.premiumVoiceHint)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Button("Open Spoken Content Settings…") {
                    openSpokenContentSettings()
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
        }
    }

    // MARK: - Helpers

    private func refresh() {
        neuralInstalled = NeuralTTSEngine.isInstalled
        systemVoices = SpeechSynthesizerService.availableVoices(for: Locale.current.language.languageCode?.identifier)
    }

    /// True when at least one premium or enhanced voice is installed for the current language.
    private var hasEnhancedVoice: Bool {
        systemVoices.contains { $0.quality != "default" }
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copyNotice = "Copied"
    }

    private func openSpokenContentSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?SpokenContent") {
            NSWorkspace.shared.open(url)
        }
    }

    private static func neuralLabel(_ voice: NeuralTTSEngine.Voice) -> String {
        var label = "\(voice.name) · \(voice.detail)"
        if let tag = voice.tag {
            label += " · \(tag)"
        }
        return label
    }

    private static func voiceQualityLabel(_ quality: String) -> String {
        switch quality {
        case "premium": return "Premium"
        case "enhanced": return "Enhanced"
        default: return "Default"
        }
    }
}
