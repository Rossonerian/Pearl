import AVFoundation
import Foundation
import Speech

/// SFSpeechRecognizer-based engine. Used when SpeechAnalyzer is unavailable or fails to set up.
///
/// Forces on-device recognition when the locale supports it, requests punctuation, and reads the
/// user's current locale (falling back to en-US when the locale is not supported).
public final class LegacySpeechEngine: SpeechRecognizing, @unchecked Sendable {
    private let locale: Locale
    private let recognizer: SFSpeechRecognizer?
    private let gate = FeedGate()
    private let smoother = AudioLevelSmoother()
    private let lock = NSLock()

    // Guarded by lock
    private var active = false
    private var finalDelivered = false
    private var lastText = ""
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var onPartial: ((String) -> Void)?
    private var onFinal: ((String) -> Void)?
    private var onLevel: ((Float) -> Void)?
    private var onError: ((Error) -> Void)?

    public init(locale: Locale = .current) {
        self.locale = locale
        self.recognizer = SFSpeechRecognizer(locale: locale)
            ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    }

    public var isActive: Bool {
        withLock { active }
    }

    public func start(
        onPartial: @escaping (String) -> Void,
        onFinal: @escaping (String) -> Void,
        onLevel: @escaping (Float) -> Void,
        onError: @escaping (Error) -> Void
    ) throws {
        guard let recognizer = recognizer else {
            throw SpeechEngineError.unsupportedLocale(locale.identifier)
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        withLock {
            self.onPartial = onPartial
            self.onFinal = onFinal
            self.onLevel = onLevel
            self.onError = onError
            self.request = request
            self.active = true
            self.finalDelivered = false
            self.lastText = ""
        }
        smoother.reset()

        let gate = self.gate
        let smoother = self.smoother
        do {
            try AudioPipelineService.shared.attachBufferConsumer { [weak self] buffer in
                gate.perform { request.append(buffer) }
                let level = smoother.push(AudioPipelineService.normalizedLevel(of: buffer))
                DispatchQueue.main.async { self?.emitLevel(level) }
            }
        } catch {
            withLock {
                self.active = false
                self.request = nil
            }
            throw error
        }

        let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self = self else { return }
            if let result = result {
                let text = result.bestTranscription.formattedString
                let isFinal = result.isFinal
                DispatchQueue.main.async {
                    self.emitPartial(text)
                    // SFSpeechRecognizer can end the utterance on its own; hand that to the caller.
                    if isFinal { self.deliverFinal(text) }
                }
            }
            if let error = error {
                let nsError = error as NSError
                let benign = nsError.domain == "kAFAssistantErrorDomain" && (nsError.code == 209 || nsError.code == 216)
                DispatchQueue.main.async {
                    if !benign && self.isActive {
                        self.emitError(error)
                    }
                    // After stop(), an error or cancellation means no more text is coming.
                    if !self.isActive {
                        self.deliverFinal(self.currentText)
                    }
                }
            }
        }
        withLock { self.task = task }
    }

    public func stop() {
        let wasActive = withLock { () -> Bool in
            let was = active
            active = false
            return was
        }
        guard wasActive else { return }

        gate.close()
        AudioPipelineService.shared.detachBufferConsumer()
        let request = withLock { self.request }
        request?.endAudio()

        // Watchdog: deliver whatever we have if the recognizer never reports a final result.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self = self else { return }
            self.deliverFinal(self.currentText)
        }
    }

    public func cancel() {
        withLock {
            active = false
            finalDelivered = true
        }
        gate.close()
        AudioPipelineService.shared.detachBufferConsumer()
        let (task, request) = withLock { (self.task, self.request) }
        task?.cancel()
        request?.endAudio()
        withLock {
            self.task = nil
            self.request = nil
        }
    }

    // MARK: - Helpers

    private var currentText: String {
        withLock { lastText }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func emitPartial(_ text: String) {
        let callback = withLock { () -> ((String) -> Void)? in
            lastText = text
            return onPartial
        }
        callback?(text)
    }

    private func emitLevel(_ level: Float) {
        let callback = withLock { onLevel }
        callback?(level)
    }

    private func emitError(_ error: Error) {
        let callback = withLock { onError }
        callback?(error)
    }

    /// Main queue only. Delivers the final transcript at most once.
    private func deliverFinal(_ text: String) {
        let callback = withLock { () -> ((String) -> Void)? in
            if finalDelivered { return nil }
            finalDelivered = true
            return onFinal
        }
        callback?(text)
    }
}
