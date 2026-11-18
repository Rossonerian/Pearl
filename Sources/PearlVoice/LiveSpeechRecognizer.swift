import AVFoundation
import Foundation
import Speech

/// Real-time dictation for Pearl's voice turn.
///
/// Picks the best engine via `SpeechRecognizerFactory` (SpeechAnalyzer on macOS 26, SFSpeechRecognizer otherwise),
/// streams partial text to `onPartialTranscript`, and decides when the user has finished with `EndpointDetector`
/// (patient: waits for speech, tolerates thinking pauses, ends quickly after a finished sentence).
/// The final transcript is delivered once through `onFinalTranscript`.
///
/// All callbacks are delivered on the main queue.
public final class LiveSpeechRecognizer: NSObject, @unchecked Sendable {
    public static let shared = LiveSpeechRecognizer()

    /// Recognition locale. Defaults to the user's current locale.
    public var locale: Locale = .current

    public var onPartialTranscript: ((String) -> Void)?
    public var onFinalTranscript: ((String) -> Void)?
    /// Smoothed 0...1 mic level for the visual aura.
    public var onAudioLevelUpdated: ((Float) -> Void)?
    public var onError: ((Error) -> Void)?

    private enum Phase {
        case idle
        case listening
        case finalizing
    }

    private var phase: Phase = .idle
    private var session = 0
    private var engine: SpeechRecognizing?
    private var detector: EndpointDetector?
    private var endpointTimer: Timer?
    private var lastTranscript = ""

    public override init() {
        super.init()
    }

    /// True while the microphone is open for an utterance.
    public var active: Bool {
        phase == .listening
    }

    public func startListening() throws {
        stopListening(finishTranscription: false)

        session += 1
        let currentSession = session
        let newEngine = SpeechRecognizerFactory.makeRecognizer(locale: locale)
        lastTranscript = ""
        detector = EndpointDetector(startTime: Self.now())
        phase = .listening
        engine = newEngine

        do {
            try newEngine.start(
                onPartial: { [weak self] text in self?.handlePartial(text, session: currentSession) },
                onFinal: { [weak self] text in self?.handleEngineFinal(text, session: currentSession) },
                onLevel: { [weak self] level in self?.handleLevel(level, session: currentSession) },
                onError: { [weak self] error in self?.handleError(error, session: currentSession) }
            )
        } catch {
            phase = .idle
            engine = nil
            detector = nil
            throw error
        }
        startEndpointTimer()
    }

    /// Ends the utterance now. The final transcript is delivered after the engine finalizes its text.
    public func completeListening() {
        guard phase == .listening, let engine = engine else { return }
        phase = .finalizing
        endpointTimer?.invalidate()
        endpointTimer = nil
        let currentSession = session
        engine.stop()

        // Watchdog in case the engine never reports back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
            guard let self = self, self.session == currentSession, self.phase == .finalizing else { return }
            self.finish(with: self.lastTranscript)
        }
    }

    /// Stops listening. With `finishTranscription: true` the utterance is completed and delivered;
    /// otherwise recognition is cancelled and nothing is delivered.
    public func stopListening(finishTranscription: Bool = false) {
        if finishTranscription {
            completeListening()
            return
        }
        guard phase != .idle else { return }
        session += 1
        phase = .idle
        endpointTimer?.invalidate()
        endpointTimer = nil
        engine?.cancel()
        engine = nil
        detector = nil
    }

    public func enterStandby() {
        stopListening(finishTranscription: false)
        AudioPipelineService.shared.enterStandby()
    }

    // MARK: - Engine callbacks

    private func handlePartial(_ text: String, session currentSession: Int) {
        guard currentSession == session, phase == .listening else { return }
        lastTranscript = text
        detector?.recordPartial(text, at: Self.now())
        onPartialTranscript?(text)
    }

    private func handleLevel(_ level: Float, session currentSession: Int) {
        guard currentSession == session else { return }
        if phase == .listening {
            detector?.recordLevel(level, at: Self.now())
        }
        onAudioLevelUpdated?(level)
    }

    private func handleError(_ error: Error, session currentSession: Int) {
        guard currentSession == session else { return }
        onError?(error)
    }

    /// The engine reports its final text after `stop()`, or on its own when it ends the utterance.
    private func handleEngineFinal(_ text: String, session currentSession: Int) {
        guard currentSession == session, phase != .idle else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        finish(with: trimmed.isEmpty ? lastTranscript : trimmed)
    }

    private func finish(with transcript: String) {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        session += 1
        phase = .idle
        endpointTimer?.invalidate()
        endpointTimer = nil
        engine = nil
        detector = nil
        if !text.isEmpty {
            onFinalTranscript?(text)
        }
    }

    // MARK: - Endpointing

    private func startEndpointTimer() {
        endpointTimer?.invalidate()
        endpointTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.tickEndpoint()
        }
    }

    private func tickEndpoint() {
        guard phase == .listening, let detector = detector else { return }
        switch detector.evaluate(at: Self.now()) {
        case .wait:
            return
        case .finish(let reason):
            NSLog("[PearlVoice] Utterance ended (%@).", String(describing: reason))
            completeListening()
        }
    }

    private static func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }
}
