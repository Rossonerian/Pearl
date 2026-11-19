import AppKit
import PearlVoice
import SwiftUI

/// The Voice pane of Settings: reply engine, neural voice installation, voice pickers and sound options.
struct VoiceSettingsView: View {
    @State private var engine: TTSEngineKind = VoicePreferences.engine
    @State private var neuralVoice: String = VoicePreferences.neuralVoiceIdentifier
    @State private var neuralSpeed: Double = VoicePreferences.neuralSpeed
    @State private var systemVoice: String = VoicePreferences.preferredVoiceIdentifier ?? ""
    @State private var systemVoices: [VoiceInfo] = []
    @State private var cuesEnabled: Bool = VoicePreferences.cuesEnabled
    @State private var captionsEnabled: Bool = VoicePreferences.captionsEnabled

    var body: some View {
        Form {
            engineSection

            if engine == .neural {
                neuralSection
            } else {
                systemSection
            }

            Section(header: Label("Sound & Captions", systemImage: "speaker.wave.2")) {
                Toggle("Sound cues", isOn: $cuesEnabled)
                    .onChange(of: cuesEnabled) { _, newValue in
                        VoicePreferences.cuesEnabled = newValue
                    }
                Text("A soft tone when Pearl starts and stops listening.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Show captions", isOn: $captionsEnabled)
                    .onChange(of: captionsEnabled) { _, newValue in
                        VoicePreferences.captionsEnabled = newValue
                    }
                Text("Shows the spoken reply as text in the HUD while Pearl talks.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: refresh)
    }

    // MARK: - Engine

    private var engineSection: some View {
        Section(header: Label("Voice Engine", systemImage: "waveform")) {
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

            NeuralVoiceInstallCard()
        }
    }

    // MARK: - Neural

    private var neuralSection: some View {
        Section(header: Label("Neural Voice", systemImage: "person.wave.2")) {
            Picker("Voice", selection: $neuralVoice) {
                ForEach(NeuralTTSEngine.voices) { voice in
                    Text(Self.neuralLabel(voice)).tag(voice.id)
                }
            }
            .onChange(of: neuralVoice) { _, newValue in
                VoicePreferences.neuralVoiceIdentifier = newValue
            }

            LabeledContent("Speaking Rate") {
                HStack {
                    Slider(value: $neuralSpeed, in: 0.8...1.4, step: 0.05)
                        .frame(width: 180)
                        .accessibilityLabel("Speaking rate")
                        .accessibilityValue(String(format: "%.2f times normal", neuralSpeed))
                    Text(String(format: "%.2fx", neuralSpeed))
                        .monospacedDigit()
                        .frame(width: 48, alignment: .trailing)
                        .accessibilityHidden(true)
                }
            }
            .onChange(of: neuralSpeed) { _, newValue in
                VoicePreferences.neuralSpeed = newValue
            }

            HStack {
                Button("Preview Voice") {
                    SpeechSynthesizerService.shared.preview(voiceID: neuralVoice)
                }
                .buttonStyle(.bordered)
                .disabled(!NeuralTTSEngine.isInstalled)
                Spacer()
            }

            Text("Runs fully on this Mac after the one-time download. Nothing you say or hear leaves the device.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - System

    private var systemSection: some View {
        Section(header: Label("System Voice", systemImage: "waveform")) {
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
                .buttonStyle(.bordered)
                .disabled(systemVoices.isEmpty)
                Spacer()
            }

            if !hasEnhancedVoice {
                Text(SpeechSynthesizerService.premiumVoiceHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Open Spoken Content Settings…") {
                    openSpokenContentSettings()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    // MARK: - Helpers

    private func refresh() {
        systemVoices = SpeechSynthesizerService.availableVoices(for: Locale.current.language.languageCode?.identifier)
    }

    /// True when at least one premium or enhanced voice is installed for the current language.
    private var hasEnhancedVoice: Bool {
        systemVoices.contains { $0.quality != "default" }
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
