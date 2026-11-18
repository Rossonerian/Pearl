import AVFoundation
import Foundation

public enum NeuralTTSError: LocalizedError {
    case notInstalled
    case engineStopped
    case timeout
    case synthesis(String)
    case playback(String)

    public var errorDescription: String? {
        switch self {
        case .notInstalled: return "The neural voice is not installed. Run scripts/install_voice.sh."
        case .engineStopped: return "The neural voice stopped unexpectedly."
        case .timeout: return "The neural voice did not respond in time."
        case .synthesis(let message): return "Neural synthesis failed: \(message)"
        case .playback(let message): return "Neural playback failed: \(message)"
        }
    }
}

/// On-device neural speech: a persistent Python process (`pearl_tts_server.py`) running Kokoro-82M through
/// mlx-audio, plus a sequential player for the WAV clips it produces.
///
/// Sentences are synthesized as soon as they are enqueued, so the next clip is usually ready while the current
/// one plays. All public callbacks run on the main queue. When a sentence cannot be synthesized, `onFailure`
/// reports it together with every sentence that has not played yet, in order, and the queue stops. The caller
/// decides how to speak them instead.
public final class NeuralTTSEngine: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    public static let shared = NeuralTTSEngine()

    public static let voiceIDPrefix = "kokoro:"
    public static let defaultVoiceID = "kokoro:bf_emma"

    public struct Voice: Sendable, Equatable, Identifiable {
        /// Pearl voice identifier, for example "kokoro:bf_emma".
        public let id: String
        public let name: String
        public let detail: String
        /// Badge shown beside the voice in Settings.
        public let tag: String?
    }

    /// Voices offered for the neural engine, in display order.
    public static let voices: [Voice] = [
        Voice(id: "kokoro:bf_emma", name: "Emma", detail: "British, female", tag: "Gentle executive (recommended)"),
        Voice(id: "kokoro:bf_isabella", name: "Isabella", detail: "British, female", tag: nil),
        Voice(id: "kokoro:bm_george", name: "George", detail: "British, male", tag: "Gentle executive (recommended)"),
        Voice(id: "kokoro:bm_lewis", name: "Lewis", detail: "British, male", tag: nil),
        Voice(id: "kokoro:af_heart", name: "Heart", detail: "American, female", tag: nil),
        Voice(id: "kokoro:af_bella", name: "Bella", detail: "American, female", tag: nil),
        Voice(id: "kokoro:am_michael", name: "Michael", detail: "American, male", tag: nil)
    ]

    public static func isNeuralVoiceID(_ identifier: String) -> Bool {
        identifier.hasPrefix(voiceIDPrefix)
    }

    /// Kokoro voice name for a Pearl identifier ("kokoro:bf_emma" becomes "bf_emma").
    static func modelVoice(for identifier: String) -> String {
        isNeuralVoiceID(identifier) ? String(identifier.dropFirst(voiceIDPrefix.count)) : identifier
    }

    // MARK: - Installation

    /// ~/Library/Application Support/Pearl
    public static var applicationSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Pearl", isDirectory: true)
    }

    public static var venvDirectory: URL {
        applicationSupportDirectory.appendingPathComponent("voice-venv", isDirectory: true)
    }

    public static var pythonURL: URL {
        venvDirectory.appendingPathComponent("bin/python3")
    }

    /// Written by `scripts/install_voice.sh` after its self-test passes.
    public static var markerURL: URL {
        venvDirectory.appendingPathComponent(".pearl_voice_ok")
    }

    /// True when the voice environment exists, the installer finished, and the server script can be found.
    public static var isInstalled: Bool {
        let fileManager = FileManager.default
        return fileManager.isExecutableFile(atPath: pythonURL.path)
            && fileManager.fileExists(atPath: markerURL.path)
            && serverScriptURL != nil
    }

    /// Bundled `pearl_tts_server.py`, or the repository copy when running from a development build.
    public static var serverScriptURL: URL? {
        locateScript(named: "pearl_tts_server.py")
    }

    /// Bundled `install_voice.sh`, or the repository copy when running from a development build.
    public static var installerURL: URL? {
        locateScript(named: "install_voice.sh")
    }

    /// The Terminal command that installs the neural voice, using the installer's real path.
    public static var installCommand: String? {
        guard let url = installerURL else { return nil }
        return "bash \"\(escapedForDoubleQuotes(url.path))\""
    }

    private static func locateScript(named name: String) -> URL? {
        let fileManager = FileManager.default
        var candidates: [URL] = []
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent(name))
        }
        if let root = ProcessInfo.processInfo.environment["PEARL_REPO_ROOT"], !root.isEmpty {
            candidates.append(URL(fileURLWithPath: root).appendingPathComponent("scripts/\(name)"))
        }
        // Development builds: walk up from the executable and the working directory looking for scripts/.
        var starts: [URL] = [URL(fileURLWithPath: fileManager.currentDirectoryPath)]
        if let executable = Bundle.main.executableURL {
            starts.append(executable.deletingLastPathComponent())
        }
        for start in starts {
            var directory = start
            for _ in 0..<8 {
                candidates.append(directory.appendingPathComponent("scripts/\(name)"))
                let parent = directory.deletingLastPathComponent()
                if parent.path == directory.path { break }
                directory = parent
            }
        }
        return candidates.first { fileManager.fileExists(atPath: $0.path) }
    }

    private static func escapedForDoubleQuotes(_ text: String) -> String {
        var result = ""
        for character in text {
            if "\\\"$`".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }

    // MARK: - Public state and callbacks

    /// 0...0.8 envelope from the player's meter while a clip plays; 0 when silent.
    public var onSpeakingLevel: ((Float) -> Void)?
    /// Fires when the first clip of a run starts playing.
    public var onPlaybackStarted: (() -> Void)?
    /// Fires once the queue is empty and nothing is playing (not after `stop()`).
    public var onQueueDrained: (() -> Void)?
    /// Fires when a sentence fails. The arguments are the error and the unplayed sentences in order.
    /// The queue is cleared and no further callbacks follow for those sentences.
    public var onFailure: ((Error, [String]) -> Void)?

    /// True when the server process has loaded the model and can take requests.
    public var isReady: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return readyMirror
    }

    /// True while sentences are queued or playing.
    public var isBusy: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return busyMirror
    }

    // MARK: - Internal state

    /// requestTimeout applies after the server has answered once since its (re)start. firstRequestTimeout covers
    /// the first answer, which can still include model pipeline setup if the warm-up was skipped or failed.
    private static let limits = (
        requestTimeout: 8.0,
        firstRequestTimeout: 20.0,
        startupTimeout: 90.0,
        maxSentenceChars: 1000
    )
    /// Failures within this window count toward the session-wide disable.
    private static let failureWindow: TimeInterval = 60
    /// This many failures within failureWindow disable neural voice for the rest of the session.
    private static let maxFailuresPerWindow = 3
    private static let ignoreSIGPIPE: Bool = {
        signal(SIGPIPE, SIG_IGN)
        return true
    }()

    private let queue = DispatchQueue(label: "com.pearl.voice.neural", qos: .userInteractive)
    private let stateLock = NSLock()
    private var readyMirror = false
    private var busyMirror = false

    /// One sentence moving through synthesis and playback.
    private final class Job {
        let text: String
        let voice: String
        let speed: Double
        var requestID: String?
        var wavURL: URL?
        var error: Error?

        init(text: String, voice: String, speed: Double) {
            self.text = text
            self.voice = voice
            self.speed = speed
        }
    }

    // Everything below is confined to `queue`.
    private var jobs: [Job] = []          // unplayed, in order (including ones still synthesizing)
    private var awaiting: [Job] = []      // sent to the server, response pending, in send order
    private var playingJob: Job?
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var readBuffer = Data()
    private var ready = false
    private var requestCounter = 0
    private var timeoutWork: DispatchWorkItem?
    private var startupWork: DispatchWorkItem?
    private var player: AVAudioPlayer?
    private var playingURL: URL?
    private var levelTimer: DispatchSourceTimer?
    private var announcedStart = false
    private var wasBusy = false
    private var failureTimes: [Date] = []
    private var disabledForSession = false
    /// False from process start until the first response line arrives. Selects the first-request timeout.
    private var hasAnsweredSinceStart = false
    private var shuttingDown = false

    public override init() {
        super.init()
    }

    // MARK: - Public API

    /// Starts the server process in the background if the voice is installed. Safe to call repeatedly.
    public func warmUp() {
        queue.async { [weak self] in
            _ = self?.ensureProcess()
        }
    }

    /// Queues one sentence for synthesis and playback after the sentences before it.
    public func enqueue(_ text: String, voiceID: String, speed: Double = 1.0) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let job = Job(
            text: String(clean.prefix(Self.limits.maxSentenceChars)),
            voice: Self.modelVoice(for: voiceID),
            speed: min(2.0, max(0.5, speed))
        )
        queue.async { [weak self] in
            guard let self = self else { return }
            self.jobs.append(job)
            if !self.ensureProcess() {
                job.error = NeuralTTSEngine.isInstalled ? NeuralTTSError.engineStopped : NeuralTTSError.notInstalled
            }
            self.submitUnsent()
            self.pump()
        }
    }

    /// Stops playback now and discards queued sentences. The server process keeps running.
    public func stop() {
        queue.async { [weak self] in
            self?.stopOnQueue()
        }
    }

    /// Stops playback and the server process. Used when the app quits.
    public func shutdown() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.shuttingDown = true
            self.stopOnQueue()
            self.process?.terminate()
        }
    }

    // MARK: - Process supervision (queue-confined)

    @discardableResult
    private func ensureProcess() -> Bool {
        if process != nil { return true }
        guard !shuttingDown, !disabledForSession else { return false }
        guard NeuralTTSEngine.isInstalled, let script = NeuralTTSEngine.serverScriptURL else { return false }
        _ = Self.ignoreSIGPIPE

        let proc = Process()
        proc.executableURL = NeuralTTSEngine.pythonURL
        proc.arguments = [script.path]
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONUNBUFFERED"] = "1"
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        proc.environment = environment
        proc.currentDirectoryURL = FileManager.default.temporaryDirectory

        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        proc.standardInput = input
        proc.standardOutput = output
        proc.standardError = errors

        // Dedicated readers drain both pipes as data arrives, so the child can never block on a full pipe.
        output.fileHandleForReading.readabilityHandler = { [weak self, weak proc] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let self = self, let proc = proc else { return }
            self.queue.async { self.consumeStdout(data, from: proc) }
        }
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(whereSeparator: { $0.isNewline }).prefix(20) {
                NSLog("[PearlVoice][tts] %@", String(line.prefix(400)))
            }
        }
        proc.terminationHandler = { [weak self] finished in
            self?.queue.async { self?.processExited(finished) }
        }

        do {
            try proc.run()
        } catch {
            NSLog("[PearlVoice] Could not start the neural voice: %@", error.localizedDescription)
            return false
        }

        process = proc
        stdinHandle = input.fileHandleForWriting
        readBuffer = Data()
        ready = false
        hasAnsweredSinceStart = false
        setReadyMirror(false)

        let startup = DispatchWorkItem { [weak self, weak proc] in
            guard let self = self, let proc = proc, self.process === proc, !self.ready else { return }
            NSLog("[PearlVoice] Neural voice did not finish loading in time; restarting it.")
            proc.terminate()
        }
        startupWork = startup
        queue.asyncAfter(deadline: .now() + Self.limits.startupTimeout, execute: startup)
        return true
    }

    private func processExited(_ proc: Process) {
        guard process === proc else { return }
        process = nil
        stdinHandle = nil
        readBuffer = Data()
        ready = false
        setReadyMirror(false)
        startupWork?.cancel()
        startupWork = nil
        timeoutWork?.cancel()
        timeoutWork = nil
        awaiting.removeAll()

        if !shuttingDown {
            for job in jobs where job.wavURL == nil && job.error == nil {
                job.error = NeuralTTSError.engineStopped
            }
            recordFailure()
            scheduleRestart()
        }
        pump()
    }

    /// Counts one failure. Once maxFailuresPerWindow failures fall inside failureWindow, neural voice is disabled
    /// for the rest of the session and the reason is logged once. Callers fall back to the system voice.
    private func recordFailure() {
        guard !disabledForSession else { return }
        let now = Date()
        failureTimes = failureTimes.filter { now.timeIntervalSince($0) < Self.failureWindow }
        failureTimes.append(now)
        guard failureTimes.count >= Self.maxFailuresPerWindow else { return }
        disabledForSession = true
        process?.terminate()
        NSLog("[PearlVoice] Neural voice failed %d times within %.0f s; disabled for this session. Using the system voice.",
              Self.maxFailuresPerWindow, Self.failureWindow)
    }

    private func scheduleRestart() {
        guard !disabledForSession, process == nil else { return }
        // Failures so far within the window: 1 gives a 1 s delay, 2 gives 2 s.
        let delay = pow(2.0, Double(max(0, failureTimes.count - 1)))
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            _ = self?.ensureProcess()
        }
    }

    // MARK: - Requests and responses (queue-confined)

    private func consumeStdout(_ data: Data, from proc: Process) {
        guard process === proc else { return }
        readBuffer.append(data)
        while let newline = readBuffer.firstIndex(of: 0x0A) {
            let line = Data(readBuffer[readBuffer.startIndex..<newline])
            readBuffer.removeSubrange(readBuffer.startIndex...newline)
            handleLine(line)
        }
        if readBuffer.count > 1 << 20 {
            readBuffer.removeAll()
        }
    }

    private func handleLine(_ data: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }

        if object["ready"] == nil {
            // Any answer, including a stale one, shows the server is alive and past its first synthesis.
            hasAnsweredSinceStart = true
        }

        if let isReady = object["ready"] as? Bool {
            if isReady {
                becomeReady()
            } else {
                NSLog("[PearlVoice] Neural voice failed to start: %@", (object["error"] as? String) ?? "unknown error")
                process?.terminate()
            }
            return
        }

        guard let id = object["id"] as? String,
              let index = awaiting.firstIndex(where: { $0.requestID == id }) else {
            // A response for a sentence we no longer want (stopped or timed out). Discard its file.
            if let stale = object["wav_path"] as? String {
                try? FileManager.default.removeItem(atPath: stale)
            }
            return
        }

        let job = awaiting.remove(at: index)
        if (object["ok"] as? Bool) == true,
           let path = object["wav_path"] as? String,
           FileManager.default.fileExists(atPath: path) {
            job.wavURL = URL(fileURLWithPath: path)
        } else {
            job.error = NeuralTTSError.synthesis((object["error"] as? String) ?? "no audio returned")
        }
        armTimeout()
        pump()
    }

    private func becomeReady() {
        startupWork?.cancel()
        startupWork = nil
        ready = true
        setReadyMirror(true)
        submitUnsent()
        armTimeout()
        pump()
    }

    /// Sends every sentence that has not been sent yet. Requests are answered in order by the server.
    private func submitUnsent() {
        guard ready, stdinHandle != nil else { return }
        for job in jobs where job.requestID == nil && job.error == nil && job.wavURL == nil {
            if !send(job) { return }
        }
    }

    @discardableResult
    private func send(_ job: Job) -> Bool {
        guard let handle = stdinHandle else { return false }
        requestCounter += 1
        let id = "tts-\(requestCounter)"
        let payload: [String: Any] = ["id": id, "text": job.text, "voice": job.voice, "speed": job.speed]
        guard var data = try? JSONSerialization.data(withJSONObject: payload) else {
            job.error = NeuralTTSError.synthesis("could not encode the request")
            return false
        }
        data.append(0x0A)
        do {
            try handle.write(contentsOf: data)
        } catch {
            NSLog("[PearlVoice] Could not write to the neural voice: %@", error.localizedDescription)
            process?.terminate()
            return false
        }
        job.requestID = id
        awaiting.append(job)
        armTimeout()
        return true
    }

    /// The per-request timer covers only the request at the head of the line, so a long queue never times out
    /// requests that have not yet reached the server.
    private func armTimeout() {
        timeoutWork?.cancel()
        timeoutWork = nil
        guard ready, let head = awaiting.first else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.headTimedOut(head)
        }
        timeoutWork = work
        let limit = hasAnsweredSinceStart ? Self.limits.requestTimeout : Self.limits.firstRequestTimeout
        queue.asyncAfter(deadline: .now() + limit, execute: work)
    }

    private func headTimedOut(_ job: Job) {
        guard awaiting.first === job else { return }
        awaiting.removeFirst()
        job.error = NeuralTTSError.timeout

        if !hasAnsweredSinceStart, process != nil {
            // Still inside the first-request window: the server may be finishing its first synthesis. Fail only
            // this queue (the caller speaks the rest with the system voice), keep the process, and let its late
            // answer be discarded. Repeated timeouts still disable neural voice through recordFailure.
            NSLog("[PearlVoice] Neural voice did not answer its first request within %.0f s; using the system voice for now.",
                  Self.limits.firstRequestTimeout)
            recordFailure()
            pump()
            return
        }

        let limit = hasAnsweredSinceStart ? Self.limits.requestTimeout : Self.limits.firstRequestTimeout
        NSLog("[PearlVoice] Neural voice did not answer within %.0f s; restarting it.", limit)
        ready = false
        setReadyMirror(false)
        process?.terminate()   // processExited fails the rest of the queue, counts the failure, and schedules a restart
        pump()
    }

    // MARK: - Playback (queue-confined)

    private func pump() {
        guard player == nil else {
            updateBusy()
            return
        }
        guard let head = jobs.first else {
            updateBusy()
            return
        }
        if let error = head.error {
            failQueue(error)
            return
        }
        guard let url = head.wavURL else {
            updateBusy()
            return
        }
        do {
            let next = try AVAudioPlayer(contentsOf: url)
            next.delegate = self
            next.isMeteringEnabled = true
            next.prepareToPlay()
            guard next.play() else {
                throw NeuralTTSError.playback("the audio player refused to start")
            }
            jobs.removeFirst()
            player = next
            playingURL = url
            playingJob = head
            startLevelTimer()
            if !announcedStart {
                announcedStart = true
                notifyMain { self.onPlaybackStarted?() }
            }
        } catch {
            head.error = error
            failQueue(error)
            return
        }
        updateBusy()
    }

    private func failQueue(_ error: Error) {
        let unplayed = jobs.map { $0.text }
        for job in jobs {
            if let url = job.wavURL {
                try? FileManager.default.removeItem(at: url)
            }
        }
        jobs.removeAll()
        awaiting.removeAll()
        timeoutWork?.cancel()
        timeoutWork = nil
        announcedStart = false
        updateBusy(notify: false)
        notifyMain { self.onFailure?(error, unplayed) }
    }

    private func playbackEnded(_ finished: AVAudioPlayer) {
        guard player === finished else { return }
        cleanupPlayer()
        pump()
    }

    private func cleanupPlayer() {
        stopLevelTimer()
        player?.stop()
        player = nil
        if let url = playingURL {
            try? FileManager.default.removeItem(at: url)
        }
        playingURL = nil
        playingJob = nil
        emitLevel(0)
    }

    private func stopOnQueue() {
        cleanupPlayer()
        for job in jobs {
            if let url = job.wavURL {
                try? FileManager.default.removeItem(at: url)
            }
        }
        jobs.removeAll()
        awaiting.removeAll()
        timeoutWork?.cancel()
        timeoutWork = nil
        announcedStart = false
        wasBusy = false
        setBusyMirror(false)
        emitLevel(0)
    }

    private func updateBusy(notify: Bool = true) {
        let busy = player != nil || !jobs.isEmpty
        setBusyMirror(busy)
        if busy {
            wasBusy = true
            return
        }
        guard wasBusy else { return }
        wasBusy = false
        announcedStart = false
        emitLevel(0)
        if notify {
            notifyMain { self.onQueueDrained?() }
        }
    }

    private func startLevelTimer() {
        stopLevelTimer()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(33))
        timer.setEventHandler { [weak self] in
            self?.sampleLevel()
        }
        levelTimer = timer
        timer.resume()
    }

    private func stopLevelTimer() {
        levelTimer?.cancel()
        levelTimer = nil
    }

    private func sampleLevel() {
        guard let current = player, current.isPlaying else { return }
        current.updateMeters()
        let power = Double(current.averagePower(forChannel: 0))   // decibels, roughly -160...0
        let normalized = min(1, max(0, (power + 50) / 50))
        emitLevel(Float(normalized * 0.8))
    }

    // MARK: - Helpers

    private func emitLevel(_ level: Float) {
        notifyMain { self.onSpeakingLevel?(level) }
    }

    private func notifyMain(_ work: @escaping () -> Void) {
        DispatchQueue.main.async(execute: work)
    }

    private func setReadyMirror(_ value: Bool) {
        stateLock.lock()
        readyMirror = value
        stateLock.unlock()
    }

    private func setBusyMirror(_ value: Bool) {
        stateLock.lock()
        busyMirror = value
        stateLock.unlock()
    }

    // MARK: - AVAudioPlayerDelegate

    public func audioPlayerDidFinishPlaying(_ audioPlayer: AVAudioPlayer, successfully flag: Bool) {
        queue.async { [weak self] in
            self?.playbackEnded(audioPlayer)
        }
    }

    public func audioPlayerDecodeErrorDidOccur(_ audioPlayer: AVAudioPlayer, error: Error?) {
        queue.async { [weak self] in
            guard let self = self, self.player === audioPlayer else { return }
            let failure = error ?? NeuralTTSError.playback("the clip could not be decoded")
            if let job = self.playingJob {
                job.error = failure
                self.jobs.insert(job, at: 0)
            }
            self.cleanupPlayer()
            self.failQueue(failure)
        }
    }
}
