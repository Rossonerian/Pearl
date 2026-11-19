import Foundation
import PearlVoice

/// Voice choices persisted in UserDefaults and applied to the PearlVoice runtime.
enum VoicePreferences {
    static let engineKey = "pearl.voice.engine"
    static let neuralVoiceKey = "pearl.voice.neuralIdentifier"
    static let neuralSpeedKey = "pearl.voice.neuralSpeed"
    static let preferredVoiceKey = "pearl.voice.preferredIdentifier"
    static let cuesKey = "pearl.voice.cues"
    static let speakResponsesKey = "pearl.voice.speakResponses"
    static let captionsKey = "pearl.voice.captions"
    static let followUpKey = "pearl.voice.followUpWindow"
    static let muteUntilKey = "pearl.voice.muteUntil"

    /// Reply engine. When nothing is stored, neural is used if it is installed and system voices otherwise.
    static var engine: TTSEngineKind {
        get {
            if let raw = UserDefaults.standard.string(forKey: engineKey), let kind = TTSEngineKind(rawValue: raw) {
                return kind
            }
            return NeuralTTSEngine.isInstalled ? .neural : .system
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: engineKey)
            SpeechSynthesizerService.shared.engine = newValue
            if newValue == .neural {
                SpeechSynthesizerService.shared.warmUpNeuralEngine()
            }
        }
    }

    /// Neural voice identifier such as "kokoro:bf_emma". Unknown values fall back to the recommended voice.
    static var neuralVoiceIdentifier: String {
        get {
            let stored = UserDefaults.standard.string(forKey: neuralVoiceKey) ?? ""
            return NeuralTTSEngine.voices.contains { $0.id == stored } ? stored : NeuralTTSEngine.defaultVoiceID
        }
        set {
            UserDefaults.standard.set(newValue, forKey: neuralVoiceKey)
            SpeechSynthesizerService.shared.preferredNeuralVoiceIdentifier = newValue
        }
    }

    /// Neural speaking rate, 0.8...1.4. Defaults to 1.0.
    static var neuralSpeed: Double {
        get {
            let stored = UserDefaults.standard.object(forKey: neuralSpeedKey) as? Double ?? 1.0
            return min(1.4, max(0.8, stored))
        }
        set {
            UserDefaults.standard.set(min(1.4, max(0.8, newValue)), forKey: neuralSpeedKey)
            SpeechSynthesizerService.shared.neuralSpeed = min(1.4, max(0.8, newValue))
        }
    }

    /// Pinned system voice identifier, or nil for automatic (best installed voice).
    static var preferredVoiceIdentifier: String? {
        get { UserDefaults.standard.string(forKey: preferredVoiceKey)?.voiceNilIfEmpty }
        set {
            UserDefaults.standard.set(newValue?.voiceNilIfEmpty, forKey: preferredVoiceKey)
            SpeechSynthesizerService.shared.preferredVoiceIdentifier = newValue?.voiceNilIfEmpty
        }
    }

    /// Soft start/stop tones around each voice turn. Defaults to on.
    static var cuesEnabled: Bool {
        get { UserDefaults.standard.object(forKey: cuesKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: cuesKey)
            VoiceCues.enabled = newValue
        }
    }

    /// The saved "Speak responses" choice, ignoring any temporary mute. Defaults to on.
    static var speakResponsesPreference: Bool {
        get { UserDefaults.standard.object(forKey: speakResponsesKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: speakResponsesKey) }
    }

    /// Whether answers are spoken right now: the saved choice, unless Pearl is temporarily muted.
    static var speakResponses: Bool {
        get { speakResponsesPreference && !isMuted }
        set { speakResponsesPreference = newValue }
    }

    /// Show spoken replies as captions in the HUD. Defaults to on.
    static var captionsEnabled: Bool {
        get { UserDefaults.standard.object(forKey: captionsKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: captionsKey) }
    }

    /// Keep listening briefly after an answer so the next question needs no hotkey. Defaults to on.
    static var followUpWindowEnabled: Bool {
        get { UserDefaults.standard.object(forKey: followUpKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: followUpKey) }
    }

    /// End of a temporary mute, or nil when Pearl is not muted.
    static var muteUntil: Date? {
        get { UserDefaults.standard.object(forKey: muteUntilKey) as? Date }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: muteUntilKey)
            } else {
                UserDefaults.standard.removeObject(forKey: muteUntilKey)
            }
        }
    }

    static var isMuted: Bool {
        (muteUntil ?? .distantPast) > Date()
    }

    /// Stops spoken replies for the given interval without changing the saved "Speak responses" choice.
    static func mute(for interval: TimeInterval) {
        muteUntil = Date().addingTimeInterval(interval)
    }

    static func unmute() {
        muteUntil = nil
    }

    /// Pushes the stored choices into the runtime. Call once at launch.
    static func applyToRuntime() {
        VoiceCues.enabled = cuesEnabled
        let speech = SpeechSynthesizerService.shared
        speech.preferredVoiceIdentifier = preferredVoiceIdentifier
        speech.preferredNeuralVoiceIdentifier = neuralVoiceIdentifier
        speech.neuralSpeed = neuralSpeed
        speech.engine = engine
        if speech.engine == .neural {
            speech.warmUpNeuralEngine()
        }
    }
}

private extension String {
    var voiceNilIfEmpty: String? { isEmpty ? nil : self }
}
