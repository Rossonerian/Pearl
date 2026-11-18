import AVFoundation
import Foundation
import Speech

/// Common interface over Pearl's speech-to-text engines.
///
/// One engine instance serves one listening session. All callbacks are delivered on the main queue.
/// - `start` attaches the microphone and begins recognition. Errors that happen before audio flows are thrown
///   synchronously; later errors arrive through `onError`.
/// - `stop` ends the audio input and delivers `onFinal` exactly once, after the engine has finalized its text.
/// - `cancel` aborts recognition and delivers nothing further.
public protocol SpeechRecognizing: AnyObject {
    var isActive: Bool { get }
    func start(
        onPartial: @escaping (String) -> Void,
        onFinal: @escaping (String) -> Void,
        onLevel: @escaping (Float) -> Void,
        onError: @escaping (Error) -> Void
    ) throws
    func stop()
    func cancel()
}

public enum SpeechEngineKind: String, Sendable {
    /// macOS 26 SpeechAnalyzer + SpeechTranscriber (on-device, streaming, volatile results).
    case speechAnalyzer
    /// Legacy SFSpeechRecognizer, forced to on-device recognition when the locale supports it.
    case legacy
}

public enum SpeechEngineError: LocalizedError {
    case recognizerUnavailable(String)
    case unsupportedLocale(String)

    public var errorDescription: String? {
        switch self {
        case .recognizerUnavailable(let detail): return "Speech recognizer unavailable: \(detail)"
        case .unsupportedLocale(let id): return "Speech recognition does not support locale \(id)."
        }
    }
}

/// Picks the best available engine for this OS and builds one session engine.
public enum SpeechRecognizerFactory {
    /// `PEARL_STT_ENGINE=legacy` forces the SFSpeechRecognizer path (useful for A/B comparisons).
    public static var preferredEngine: SpeechEngineKind {
        if ProcessInfo.processInfo.environment["PEARL_STT_ENGINE"] == "legacy" {
            return .legacy
        }
        return SpeechTranscriber.isAvailable ? .speechAnalyzer : .legacy
    }

    public static func makeRecognizer(locale: Locale = .current) -> SpeechRecognizing {
        switch preferredEngine {
        case .speechAnalyzer: return SpeechAnalyzerEngine(locale: locale)
        case .legacy: return LegacySpeechEngine(locale: locale)
        }
    }
}

/// Exponential smoother for the visual aura: fast attack, slower release.
public final class AudioLevelSmoother: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Float = 0
    private let attack: Float
    private let release: Float

    public init(attack: Float = 0.6, release: Float = 0.25) {
        self.attack = attack
        self.release = release
    }

    public func push(_ raw: Float) -> Float {
        lock.lock()
        defer { lock.unlock() }
        let target = min(1, max(0, raw))
        let k = target > value ? attack : release
        value += (target - value) * k
        return value
    }

    public func reset() {
        lock.lock()
        value = 0
        lock.unlock()
    }
}

/// Gate that stops audio-thread feeding once a session is stopping, so no buffer is appended after endAudio().
final class FeedGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = true

    func close() {
        lock.lock()
        open = false
        lock.unlock()
    }

    /// Runs `body` only while the gate is open. The lock is held for the duration, so `close()` waits for it.
    func perform(_ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        if open { body() }
    }
}
