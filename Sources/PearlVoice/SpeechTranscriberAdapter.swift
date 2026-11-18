import AVFoundation
import Foundation
import Speech

public protocol STTAdapter: Sendable {
    func transcribe(audioSamples: [Float]) async throws -> String
}

// MARK: - Shared SpeechAnalyzer helpers

/// Converts tap buffers to the analyzer's required format. Always returns a fresh buffer, because the audio
/// tap reuses its buffers after the callback returns.
final class PCMFormatConverter: @unchecked Sendable {
    private let target: AVAudioFormat
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?

    init(target: AVAudioFormat) {
        self.target = target
    }

    func convert(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if converter == nil || sourceFormat?.isEqual(input.format) != true {
            converter = AVAudioConverter(from: input.format, to: target)
            sourceFormat = input.format
        }
        guard let converter = converter, input.frameLength > 0 else { return nil }

        let ratio = target.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 256
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }

        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }
}

enum SpeechAnalyzerSupport {
    /// The requested locale if SpeechTranscriber supports it, otherwise en-US, otherwise nil.
    static func resolveLocale(_ requested: Locale) async -> Locale? {
        if let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: requested) {
            return resolved
        }
        return await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US"))
    }

    /// Reserves the locale and downloads/installs the on-device model when it is not installed yet.
    static func prepareAssets(for transcriber: SpeechTranscriber, locale: Locale) async throws {
        do {
            _ = try await AssetInventory.reserve(locale: locale)
        } catch {
            NSLog("[PearlVoice] Could not reserve speech locale %@: %@", locale.identifier, error.localizedDescription)
        }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            NSLog("[PearlVoice] Installing on-device speech model for %@", locale.identifier)
            try await request.downloadAndInstall()
        }
    }

    static func join(_ base: String, _ piece: String) -> String {
        let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return base }
        if base.isEmpty { return trimmed }
        return base + " " + trimmed
    }
}

// MARK: - Streaming engine (SpeechAnalyzer + SpeechTranscriber)

/// Live microphone recognition on macOS 26 using SpeechAnalyzer with SpeechTranscriber.
///
/// Streams the shared pipeline's audio into the analyzer, reports volatile (partial) text as it forms, and
/// finalizes on `stop()`. If the model cannot be prepared, it transparently falls back to `LegacySpeechEngine`.
public final class SpeechAnalyzerEngine: SpeechRecognizing, @unchecked Sendable {
    private let locale: Locale
    private let gate = FeedGate()
    private let smoother = AudioLevelSmoother()
    private let lock = NSLock()

    // Guarded by lock
    private var active = false
    private var finalDelivered = false
    private var finalized = ""
    private var volatileText = ""
    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var fallback: LegacySpeechEngine?
    private var onPartial: ((String) -> Void)?
    private var onFinal: ((String) -> Void)?
    private var onLevel: ((Float) -> Void)?
    private var onError: ((Error) -> Void)?

    public init(locale: Locale = .current) {
        self.locale = locale
    }

    public var isActive: Bool {
        withLock { fallback?.isActive ?? active }
    }

    public func start(
        onPartial: @escaping (String) -> Void,
        onFinal: @escaping (String) -> Void,
        onLevel: @escaping (Float) -> Void,
        onError: @escaping (Error) -> Void
    ) throws {
        withLock {
            self.onPartial = onPartial
            self.onFinal = onFinal
            self.onLevel = onLevel
            self.onError = onError
            self.active = true
            self.finalDelivered = false
            self.finalized = ""
            self.volatileText = ""
        }
        smoother.reset()
        Task { await self.setUp() }
    }

    public func stop() {
        if let legacy = withLock({ fallback }) {
            legacy.stop()
            withLock { active = false }
            return
        }
        let wasActive = withLock { () -> Bool in
            let was = active
            active = false
            return was
        }
        guard wasActive else { return }

        gate.close()
        AudioPipelineService.shared.detachBufferConsumer()
        let (continuation, analyzer, results) = withLock { (inputContinuation, self.analyzer, resultsTask) }
        continuation?.finish()

        Task {
            do {
                try await analyzer?.finalizeAndFinishThroughEndOfInput()
            } catch {
                self.reportError(error)
            }
            await results?.value
            self.deliverFinal()
        }

        // Watchdog: never leave the caller waiting if finalization stalls.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            self?.deliverFinal()
        }
    }

    public func cancel() {
        if let legacy = withLock({ fallback }) {
            legacy.cancel()
            withLock { active = false }
            return
        }
        let (continuation, analyzer) = withLock { () -> (AsyncStream<AnalyzerInput>.Continuation?, SpeechAnalyzer?) in
            active = false
            finalDelivered = true
            return (inputContinuation, self.analyzer)
        }
        gate.close()
        AudioPipelineService.shared.detachBufferConsumer()
        continuation?.finish()
        Task { await analyzer?.cancelAndFinishNow() }
    }

    // MARK: - Setup

    private func setUp() async {
        guard isActive else { return }
        do {
            guard SpeechTranscriber.isAvailable else {
                throw SpeechEngineError.recognizerUnavailable("SpeechTranscriber is not available on this Mac")
            }
            guard let resolved = await SpeechAnalyzerSupport.resolveLocale(locale) else {
                throw SpeechEngineError.unsupportedLocale(locale.identifier)
            }
            let transcriber = SpeechTranscriber(
                locale: resolved,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults],
                attributeOptions: []
            )
            try await SpeechAnalyzerSupport.prepareAssets(for: transcriber, locale: resolved)
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
                throw SpeechEngineError.recognizerUnavailable("no audio format compatible with the speech model")
            }
            guard isActive else { return }

            let analyzer = SpeechAnalyzer(modules: [transcriber])
            let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
            let results = Task { [weak self] in
                do {
                    for try await result in transcriber.results {
                        self?.handle(result)
                    }
                } catch {
                    self?.reportError(error)
                }
            }
            withLock {
                self.analyzer = analyzer
                self.inputContinuation = continuation
                self.resultsTask = results
            }
            try await analyzer.start(inputSequence: stream)

            let converter = PCMFormatConverter(target: format)
            let gate = self.gate
            let smoother = self.smoother
            try AudioPipelineService.shared.attachBufferConsumer { [weak self] buffer in
                gate.perform {
                    if let converted = converter.convert(buffer) {
                        continuation.yield(AnalyzerInput(buffer: converted))
                    }
                }
                let level = smoother.push(AudioPipelineService.normalizedLevel(of: buffer))
                DispatchQueue.main.async { self?.emitLevel(level) }
            }
            // stop() may have run while we were attaching; make sure the tap is not left behind.
            if !isActive {
                AudioPipelineService.shared.detachBufferConsumer()
            }
            NSLog("[PearlVoice] Speech engine: SpeechAnalyzer (%@)", resolved.identifier)
        } catch {
            // Release any half-started analyzer before falling back.
            let (continuation, analyzer) = withLock { (inputContinuation, self.analyzer) }
            continuation?.finish()
            await analyzer?.cancelAndFinishNow()
            withLock {
                self.inputContinuation = nil
                self.analyzer = nil
            }
            guard isActive else { return }
            NSLog("[PearlVoice] SpeechAnalyzer unavailable (%@); falling back to SFSpeechRecognizer.", error.localizedDescription)
            await fallBackToLegacy()
        }
    }

    private func fallBackToLegacy() async {
        let legacy = LegacySpeechEngine(locale: locale)
        let callbacks = withLock { () -> (((String) -> Void)?, ((String) -> Void)?, ((Float) -> Void)?, ((Error) -> Void)?) in
            (onPartial, onFinal, onLevel, onError)
        }
        withLock { fallback = legacy }
        do {
            try legacy.start(
                onPartial: { callbacks.0?($0) },
                onFinal: { [weak self] text in
                    self?.withLock { self?.finalDelivered = true }
                    callbacks.1?(text)
                },
                onLevel: { callbacks.2?($0) },
                onError: { callbacks.3?($0) }
            )
        } catch {
            withLock { active = false }
            DispatchQueue.main.async { callbacks.3?(error) }
        }
    }

    // MARK: - Results

    private func handle(_ result: SpeechTranscriber.Result) {
        let text = String(result.text.characters)
        let (combined, callback) = withLock { () -> (String, ((String) -> Void)?) in
            if result.isFinal {
                finalized = SpeechAnalyzerSupport.join(finalized, text)
                volatileText = ""
            } else {
                volatileText = text
            }
            return (SpeechAnalyzerSupport.join(finalized, volatileText), onPartial)
        }
        DispatchQueue.main.async { callback?(combined) }
    }

    private func emitLevel(_ level: Float) {
        let callback = withLock { onLevel }
        callback?(level)
    }

    private func reportError(_ error: Error) {
        let callback = withLock { onError }
        DispatchQueue.main.async { callback?(error) }
    }

    /// Delivers the final transcript at most once, on the main queue.
    private func deliverFinal() {
        let (text, callback) = withLock { () -> (String, ((String) -> Void)?) in
            (SpeechAnalyzerSupport.join(finalized, volatileText), onFinal)
        }
        let shouldDeliver = withLock { () -> Bool in
            if finalDelivered { return false }
            finalDelivered = true
            return true
        }
        guard shouldDeliver else { return }
        DispatchQueue.main.async { callback?(text) }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

// MARK: - One-shot adapter

/// Transcribes a finished buffer of 16 kHz mono Float samples with SpeechAnalyzer.
public final class SpeechTranscriberAdapter: STTAdapter, @unchecked Sendable {
    public static let shared = SpeechTranscriberAdapter()

    private let locale: Locale

    public init(locale: Locale = .current) {
        self.locale = locale
    }

    public func transcribe(audioSamples: [Float]) async throws -> String {
        guard !audioSamples.isEmpty else {
            return ""
        }
        guard SpeechTranscriber.isAvailable else {
            throw SpeechEngineError.recognizerUnavailable("SpeechTranscriber is not available on this Mac")
        }
        guard let resolved = await SpeechAnalyzerSupport.resolveLocale(locale) else {
            throw SpeechEngineError.unsupportedLocale(locale.identifier)
        }

        let transcriber = SpeechTranscriber(locale: resolved, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
        try await SpeechAnalyzerSupport.prepareAssets(for: transcriber, locale: resolved)
        guard let target = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw SpeechEngineError.recognizerUnavailable("no audio format compatible with the speech model")
        }

        guard let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let pcm = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(audioSamples.count)),
              let channel = pcm.floatChannelData?[0] else {
            throw SpeechEngineError.recognizerUnavailable("could not allocate audio buffer")
        }
        pcm.frameLength = AVAudioFrameCount(audioSamples.count)
        for (index, sample) in audioSamples.enumerated() {
            channel[index] = sample
        }
        guard let converted = PCMFormatConverter(target: target).convert(pcm) else {
            throw SpeechEngineError.recognizerUnavailable("audio format conversion failed")
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collector = Task { () -> String in
            var text = ""
            for try await result in transcriber.results where result.isFinal {
                text = SpeechAnalyzerSupport.join(text, String(result.text.characters))
            }
            return text
        }

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        continuation.yield(AnalyzerInput(buffer: converted))
        continuation.finish()
        _ = try await analyzer.analyzeSequence(stream)
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return try await collector.value
    }
}
