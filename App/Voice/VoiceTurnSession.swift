import Foundation
import PearlVoice

/// One listening turn: a microphone engine from `SpeechRecognizerFactory` plus endpointing.
///
/// Partial transcripts only feed the `EndpointDetector`; they are never shown in the HUD.
/// `onFinal` fires exactly once per turn, with the transcript (possibly empty).
/// Callbacks and calls are expected on the main queue.
final class VoiceTurnSession: @unchecked Sendable {
    var onLevel: ((Float) -> Void)?
    var onFinal: ((String) -> Void)?
    var onError: ((Error) -> Void)?

    private var engine: SpeechRecognizing?
    private var detector: EndpointDetector?
    private var timer: Timer?
    private var lastTranscript = ""
    private var finalizing = false
    /// Bumped whenever a turn starts, completes or is cancelled, so late engine callbacks are dropped.
    private var generation = 0

    var isActive: Bool { engine != nil }

    /// Starts a turn. Falls back to the legacy SFSpeechRecognizer engine when the preferred engine cannot start.
    func start(locale: Locale = .current) throws {
        cancel()
        generation += 1
        let current = generation

        func callbacks(_ engine: SpeechRecognizing) throws {
            try engine.start(
                onPartial: { [weak self] text in self?.handlePartial(text, current) },
                onFinal: { [weak self] text in self?.handleFinal(text, current) },
                onLevel: { [weak self] level in self?.handleLevel(level, current) },
                onError: { [weak self] error in self?.handleError(error, current) }
            )
        }

        let preferred: SpeechRecognizing = SpeechRecognizerFactory.makeRecognizer(locale: locale)
        engine = preferred
        lastTranscript = ""
        finalizing = false
        do {
            try callbacks(preferred)
        } catch {
            guard !(preferred is LegacySpeechEngine) else {
                engine = nil
                throw error
            }
            NSLog("[Pearl] Preferred speech engine failed (%@); using legacy engine.", error.localizedDescription)
            let legacy = LegacySpeechEngine(locale: locale)
            engine = legacy
            do {
                try callbacks(legacy)
            } catch {
                engine = nil
                throw error
            }
        }
        detector = EndpointDetector(startTime: Self.now())
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.tick(current)
        }
    }

    /// Ends the utterance now. The engine finalizes its text; `onFinal` follows (with a watchdog).
    func complete() {
        guard let engine = engine, !finalizing else { return }
        finalizing = true
        timer?.invalidate()
        timer = nil
        let current = generation
        engine.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
            guard let self = self, self.generation == current, self.finalizing else { return }
            self.deliver(self.lastTranscript)
        }
    }

    /// Aborts the turn. Nothing is delivered.
    func cancel() {
        generation += 1
        timer?.invalidate()
        timer = nil
        engine?.cancel()
        engine = nil
        detector = nil
        finalizing = false
    }

    // MARK: - Private

    private func deliver(_ transcript: String) {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        generation += 1
        timer?.invalidate()
        timer = nil
        engine = nil
        detector = nil
        finalizing = false
        onFinal?(text)
    }

    private func handlePartial(_ text: String, _ current: Int) {
        guard current == generation, engine != nil, !finalizing else { return }
        lastTranscript = text
        detector?.recordPartial(text, at: Self.now())
    }

    private func handleLevel(_ level: Float, _ current: Int) {
        guard current == generation else { return }
        if !finalizing {
            detector?.recordLevel(level, at: Self.now())
        }
        onLevel?(level)
    }

    private func handleError(_ error: Error, _ current: Int) {
        guard current == generation else { return }
        onError?(error)
    }

    private func handleFinal(_ text: String, _ current: Int) {
        guard current == generation, engine != nil else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        deliver(trimmed.isEmpty ? lastTranscript : trimmed)
    }

    private func tick(_ current: Int) {
        guard current == generation, !finalizing, let detector = detector else { return }
        switch detector.evaluate(at: Self.now()) {
        case .wait:
            return
        case .finish(let reason):
            NSLog("[Pearl] Utterance ended (%@).", String(describing: reason))
            complete()
        }
    }

    private static func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }
}
