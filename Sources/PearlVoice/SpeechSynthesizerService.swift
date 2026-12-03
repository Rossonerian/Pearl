import AVFoundation
import Foundation
import PearlCore

/// A voice that can be offered in a Settings picker.
public struct VoiceInfo: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    /// BCP-47 language tag, e.g. "en-US".
    public let language: String
    /// "premium", "enhanced" or "default".
    public let quality: String
}

/// Which speech engine reads Pearl's replies.
public enum TTSEngineKind: String, Sendable, CaseIterable {
    /// On-device Kokoro-82M through `NeuralTTSEngine`. Needs the one-time installer.
    case neural
    /// Apple's AVSpeechSynthesizer voices.
    case system
}

public final class SpeechSynthesizerService: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    public static let shared = SpeechSynthesizerService()

    public static let premiumVoiceHint =
        "Install a Premium voice in System Settings › Accessibility › Spoken Content › System Voice › Manage Voices"

    private let synthesizer = AVSpeechSynthesizer()
    private let speechQueue = DispatchQueue(label: "com.pearl.voice.tts", qos: .userInteractive)
    private let stateLock = NSLock()
    private let chunker = SentenceChunker()
    /// Confined to speechQueue. Drops fenced code from streamed replies before they are split into sentences.
    private var fenceFilter = StreamingCodeFenceFilter()
    private let neural = NeuralTTSEngine.shared

    // Guarded by stateLock
    private var isPlaying = false
    private var pending: [ObjectIdentifier: AVSpeechUtterance] = [:]
    private var streamingOpen = false
    private var announcedStart = false
    private var levelGeneration = 0
    /// True while neural sentences are queued or playing.
    private var neuralActive = false

    // Confined to speechQueue
    /// Engine chosen for the current run of speech. Chosen once per run so one reply never mixes voices.
    private var turnEngine: TTSEngineKind?

    /// Pin a specific system voice (an identifier from `availableVoices`). nil selects the best installed voice automatically.
    public var preferredVoiceIdentifier: String?

    /// Engine used for replies. Defaults to neural when it is installed, otherwise system.
    public var engine: TTSEngineKind = NeuralTTSEngine.isInstalled ? .neural : .system

    /// Neural voice identifier, for example "kokoro:bf_emma".
    public var preferredNeuralVoiceIdentifier: String = NeuralTTSEngine.defaultVoiceID

    /// Speaking rate for the neural engine (0.5...2.0). System voices keep their own rate.
    public var neuralSpeed: Double = 1.0

    public var onPlaybackStarted: (() -> Void)?
    /// Fires once when the queue drains (not once per sentence), and after `stopPlayback()`.
    public var onPlaybackFinished: (() -> Void)?
    /// Called on the main queue with a 0...0.8 envelope while speaking: a pulse per word, 0 when silent.
    public var onSpeakingLevel: ((Float) -> Void)?

    public override init() {
        super.init()
        synthesizer.delegate = self
        neural.onSpeakingLevel = { [weak self] level in
            self?.onSpeakingLevel?(level)
        }
        neural.onPlaybackStarted = { [weak self] in
            self?.speechQueue.async { self?.announceStartIfNeeded() }
        }
        neural.onQueueDrained = { [weak self] in
            guard let self = self else { return }
            self.speechQueue.async {
                self.stateLock.lock()
                self.neuralActive = self.neural.isBusy
                self.stateLock.unlock()
                self.finishIfIdle()
            }
        }
        neural.onFailure = { [weak self] error, unplayed in
            self?.speechQueue.async { self?.handleNeuralFailure(error, unplayed) }
        }
    }

    // MARK: - Speaking

    /// Speaks a complete answer. `voiceLocale` (e.g. "en-GB") optionally overrides the language used for system voice selection.
    public func speak(text: String, voiceLocale: String? = nil) {
        let clean = SpeakableText.make(from: text)
        guard !clean.isEmpty else { return }
        speechQueue.async { [weak self] in
            self?.speakOnQueue(clean, language: voiceLocale)
        }
    }

    /// Appends streamed text (for example model tokens). Each completed sentence is queued as soon as it is
    /// recognised, so speech starts on the first sentence. Call `finishStreaming()` when the stream ends.
    public func speakStreaming(append text: String) {
        speechQueue.async { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            self.streamingOpen = true
            self.stateLock.unlock()
            for sentence in self.chunker.append(token: self.fenceFilter.filter(text)) {
                self.speakOnQueue(sentence, language: nil)
            }
        }
    }

    /// Flushes any trailing partial sentence and closes the streaming session.
    public func finishStreaming() {
        speechQueue.async { [weak self] in
            guard let self = self else { return }
            let tail = self.fenceFilter.finish()
            if !tail.isEmpty {
                for sentence in self.chunker.append(token: tail) {
                    self.speakOnQueue(sentence, language: nil)
                }
            }
            for sentence in self.chunker.finish() {
                self.speakOnQueue(sentence, language: nil)
            }
            self.stateLock.lock()
            self.streamingOpen = false
            self.stateLock.unlock()
            self.finishIfIdle()
        }
    }

    public func stopPlayback() {
        speechQueue.async { [weak self] in
            guard let self = self else { return }
            self.chunker.reset()
            self.fenceFilter.reset()
            self.stateLock.lock()
            self.streamingOpen = false
            self.pending.removeAll()
            self.isPlaying = false
            self.announcedStart = false
            self.neuralActive = false
            self.stateLock.unlock()
            self.turnEngine = nil
            self.neural.stop()
            if self.synthesizer.isSpeaking {
                self.synthesizer.stopSpeaking(at: .immediate)
            }
            self.emitSpeakingLevel(0)
            DispatchQueue.main.async {
                self.onPlaybackFinished?()
            }
        }
    }

    /// Speaks a short sample with a specific voice, without changing the preferred voice.
    /// Identifiers with the "kokoro:" prefix use the neural engine; anything else is an AVSpeech voice.
    public func preview(voiceID: String) {
        let sample = "Hi, I'm Pearl. This is how I sound."
        if NeuralTTSEngine.isNeuralVoiceID(voiceID) {
            speechQueue.async { [weak self] in
                guard let self = self else { return }
                self.neural.stop()
                self.enqueueNeuralOnQueue(sample, voiceID: voiceID)
            }
            return
        }
        speechQueue.async { [weak self] in
            guard let self = self, let voice = AVSpeechSynthesisVoice(identifier: voiceID) else { return }
            let utterance = self.makeUtterance(sample, voice: voice)
            self.stateLock.lock()
            self.pending[ObjectIdentifier(utterance)] = utterance
            self.isPlaying = true
            self.stateLock.unlock()
            self.synthesizer.speak(utterance)
        }
    }

    public var speaking: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return synthesizer.isSpeaking || isPlaying || neuralActive
    }

    /// Starts the neural server in the background so the first reply does not wait for the model to load.
    public func warmUpNeuralEngine() {
        neural.warmUp()
    }

    // MARK: - Voices

    /// Installed, non-novelty voices for a language (for example "en" or "en-US"), best first:
    /// premium, then enhanced, then default; same-region voices before other regions of the same language.
    /// nil uses the current locale's language.
    public static func availableVoices(for language: String?) -> [VoiceInfo] {
        rankedVoices(for: language).map {
            VoiceInfo(
                id: $0.identifier,
                name: $0.name,
                language: $0.language,
                quality: qualityName($0.quality)
            )
        }
    }

    /// The voice used when no explicit identifier is set.
    public static func bestVoice(for language: String?, preferredIdentifier: String? = nil) -> AVSpeechSynthesisVoice? {
        if let id = preferredIdentifier, let voice = AVSpeechSynthesisVoice(identifier: id) {
            return voice
        }
        let requested = requestedLanguage(language)
        var ranked = rankedVoices(for: requested)
        if ranked.isEmpty && !requested.hasPrefix("en") {
            ranked = rankedVoices(for: "en-US")
        }
        guard let top = ranked.first else {
            return AVSpeechSynthesisVoice(language: requested) ?? AVSpeechSynthesisVoice(language: "en-US")
        }
        if top.quality == .default {
            logPremiumHintOnce(language: requested)
        }
        return top
    }

    private static func rankedVoices(for language: String?) -> [AVSpeechSynthesisVoice] {
        let requested = requestedLanguage(language)
        let primary = primaryLanguage(requested)
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { !$0.voiceTraits.contains(.isNoveltyVoice) }
            .filter { primaryLanguage($0.language) == primary }
            .sorted { lhs, rhs in
                if lhs.quality != rhs.quality { return lhs.quality.rawValue > rhs.quality.rawValue }
                let lhsRegion = lhs.language == requested
                let rhsRegion = rhs.language == requested
                if lhsRegion != rhsRegion { return lhsRegion }
                return lhs.name < rhs.name
            }
    }

    private static func requestedLanguage(_ language: String?) -> String {
        if let language = language, !language.isEmpty {
            return language.replacingOccurrences(of: "_", with: "-")
        }
        let locale = Locale.current
        let code = locale.language.languageCode?.identifier ?? "en"
        if let region = locale.region?.identifier {
            return "\(code)-\(region)"
        }
        return code
    }

    private static func primaryLanguage(_ tag: String) -> String {
        String(tag.prefix(while: { $0 != "-" && $0 != "_" })).lowercased()
    }

    private static func qualityName(_ quality: AVSpeechSynthesisVoiceQuality) -> String {
        switch quality {
        case .premium: return "premium"
        case .enhanced: return "enhanced"
        default: return "default"
        }
    }

    private static let hintLock = NSLock()
    private static var hintLogged = false

    private static func logPremiumHintOnce(language: String) {
        hintLock.lock()
        let alreadyLogged = hintLogged
        hintLogged = true
        hintLock.unlock()
        guard !alreadyLogged else { return }
        NSLog("[PearlVoice] No Premium or Enhanced voice installed for %@. %@", language, premiumVoiceHint)
    }

    // MARK: - Internals

    private func makeUtterance(_ text: String, voice: AVSpeechSynthesisVoice? = nil, language: String? = nil) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice ?? Self.bestVoice(for: language, preferredIdentifier: preferredVoiceIdentifier)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        utterance.pitchMultiplier = 1.0
        utterance.volume = 1.0
        utterance.preUtteranceDelay = 0
        utterance.postUtteranceDelay = 0
        utterance.prefersAssistiveTechnologySettings = false
        return utterance
    }

    /// Must run on `speechQueue`. Routes one sentence to the engine chosen for this run of speech.
    private func speakOnQueue(_ text: String, language: String?) {
        // Streamed sentences arrive with markdown, links and paths; full replies are already clean (this is idempotent).
        let text = SpeakableText.make(from: text)
        guard !text.isEmpty else { return }
        if currentTurnEngine() == .neural {
            enqueueNeuralOnQueue(text, voiceID: preferredNeuralVoiceIdentifier)
        } else {
            speakWithSystemOnQueue(text, language: language)
        }
    }

    /// Must run on `speechQueue`. Picks the engine once per run of speech. Neural is used only when it is selected,
    /// installed and already loaded, so a reply never starts on one voice and continues on another.
    private func currentTurnEngine() -> TTSEngineKind {
        if let turnEngine = turnEngine {
            return turnEngine
        }
        var chosen = TTSEngineKind.system
        if engine == .neural && NeuralTTSEngine.isInstalled {
            if neural.isReady {
                chosen = .neural
            } else {
                // Load the model now; this reply uses the system voice and the next one uses neural.
                neural.warmUp()
            }
        }
        turnEngine = chosen
        return chosen
    }

    /// Must run on `speechQueue`.
    private func enqueueNeuralOnQueue(_ text: String, voiceID: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        stateLock.lock()
        neuralActive = true
        isPlaying = true
        stateLock.unlock()
        neural.enqueue(clean, voiceID: voiceID, speed: neuralSpeed)
    }

    /// Must run on `speechQueue`. The neural engine failed: speak what it has not played with the system voice.
    private func handleNeuralFailure(_ error: Error, _ unplayed: [String]) {
        NSLog("[PearlVoice] Neural voice failed (%@); the rest of this reply uses the system voice.", error.localizedDescription)
        stateLock.lock()
        neuralActive = false
        stateLock.unlock()
        turnEngine = .system
        for sentence in unplayed {
            speakWithSystemOnQueue(sentence, language: nil)
        }
        finishIfIdle()
    }

    /// Must run on `speechQueue`.
    private func speakWithSystemOnQueue(_ text: String, language: String?) {
        let utterance = makeUtterance(text, language: language)
        stateLock.lock()
        pending[ObjectIdentifier(utterance)] = utterance
        isPlaying = true
        stateLock.unlock()
        synthesizer.speak(utterance)
    }

    /// Must run on `speechQueue`. Fires `onPlaybackFinished` if everything queued has played and no stream is open.
    private func finishIfIdle() {
        var shouldFinish = false
        stateLock.lock()
        if pending.isEmpty && !neuralActive && !streamingOpen && announcedStart {
            announcedStart = false
            isPlaying = false
            shouldFinish = true
        }
        stateLock.unlock()
        if shouldFinish {
            turnEngine = nil
            DispatchQueue.main.async { self.onPlaybackFinished?() }
        }
    }

    /// Must run on `speechQueue`. Marks playback as started and notifies once per run.
    private func announceStartIfNeeded() {
        var shouldAnnounce = false
        stateLock.lock()
        isPlaying = true
        if !announcedStart {
            announcedStart = true
            shouldAnnounce = true
        }
        stateLock.unlock()
        if shouldAnnounce {
            DispatchQueue.main.async { self.onPlaybackStarted?() }
        }
    }

    private func utteranceEnded(_ utterance: AVSpeechUtterance) {
        stateLock.lock()
        pending.removeValue(forKey: ObjectIdentifier(utterance))
        stateLock.unlock()
        emitSpeakingLevel(0)
        speechQueue.async { [weak self] in self?.finishIfIdle() }
    }

    private func emitSpeakingLevel(_ level: Float) {
        stateLock.lock()
        levelGeneration += 1
        stateLock.unlock()
        DispatchQueue.main.async {
            self.onSpeakingLevel?(level)
        }
    }

    // MARK: - AVSpeechSynthesizerDelegate

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        announceStartIfNeeded()
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        utteranceEnded(utterance)
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        utteranceEnded(utterance)
    }

    /// Gentle mouth-movement envelope: one pulse per spoken word, scaled by word length, decaying after 120 ms.
    public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        guard characterRange.location != NSNotFound, characterRange.length > 0 else { return }
        let word = (utterance.speechString as NSString).substring(with: characterRange)
        let pulse = Float(0.4 + 0.4 * min(1.0, Double(word.count) / 8.0))
        emitSpeakingLevel(pulse)

        stateLock.lock()
        let generation = levelGeneration
        stateLock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let stillCurrent = self.levelGeneration == generation
            self.stateLock.unlock()
            if stillCurrent {
                self.onSpeakingLevel?(0.1)
            }
        }
    }
}
