import Foundation

public enum MLXProviderError: Error, LocalizedError, Sendable, Equatable {
    case disabled
    case memoryPressureRefused
    case runtimeUnavailable(String)
    case executionFailed(String)
    
    public var errorDescription: String? {
        switch self {
        case .disabled:
            return "MLX Provider is disabled."
        case .memoryPressureRefused:
            return "MLX Provider refused execution due to active system memory pressure."
        case .runtimeUnavailable(let reason):
            return "MLX runtime unavailable: \(reason)"
        case .executionFailed(let reason):
            return "MLX execution failed: \(reason)"
        }
    }
}

public final class MLXProvider: ModelProvider, @unchecked Sendable {
    public static let shared = MLXProvider()
    public let name = "MLX-Local"
    public let modelID: String
    public let isLocal = true
    public let maxAllowedTier = ToolTier.t2ReadPersonal
    
    public let idleUnloadSeconds: TimeInterval
    
    private let lock = NSLock()
    private var _isLoaded: Bool = false
    /// Memory pressure is transient: while the deadline is in the future, work is refused.
    /// After the cooldown elapses the provider may reload on the next request.
    private var _memoryPressureExpiresAt: Date?
    private static let memoryPressureCooldown: TimeInterval = 60
    /// Upper bound for a single `mlx_lm.generate` run once the model is cached locally.
    private static let generateTimeout: TimeInterval = 600
    /// First run downloads the model weights (~850 MB), so allow far longer when it is not cached yet.
    private static let firstRunDownloadTimeout: TimeInterval = 1800
    private var idleTimer: DispatchSourceTimer?
    
    public typealias InferenceRunner = @Sendable (_ modelID: String, _ prompt: String, _ context: ModelExecutionContext) async throws -> String
    private let customRunner: InferenceRunner?
    
    public var isLoaded: Bool {
        lock.withLock { _isLoaded }
    }
    
    public var estimatedModelFootprintMB: Double {
        return isLoaded ? 850.0 : 0.0
    }
    
    public var isUnderMemoryPressure: Bool {
        lock.withLock { isUnderMemoryPressureLocked }
    }
    
    /// Must be called with `lock` held.
    private var isUnderMemoryPressureLocked: Bool {
        guard let expiresAt = _memoryPressureExpiresAt else { return false }
        if Date() >= expiresAt {
            _memoryPressureExpiresAt = nil
            return false
        }
        return true
    }
    
    public init(
        modelID: String = PearlConfig.load().mlxModelID,
        idleUnloadSeconds: TimeInterval = TimeInterval(PearlConfig.load().mlxIdleUnloadSeconds),
        runner: InferenceRunner? = nil
    ) {
        self.modelID = modelID
        self.idleUnloadSeconds = idleUnloadSeconds
        self.customRunner = runner
    }
    
    public func setMemoryPressure(active: Bool) {
        lock.withLock {
            if active {
                // Unload now and refuse work for the cooldown window only; the flag then clears itself.
                _memoryPressureExpiresAt = Date().addingTimeInterval(Self.memoryPressureCooldown)
                _isLoaded = false
                cancelIdleTimerLocked()
            } else {
                _memoryPressureExpiresAt = nil
            }
        }
    }
    
    public func unload() {
        lock.withLock {
            _isLoaded = false
            cancelIdleTimerLocked()
        }
    }
    
    private func cancelIdleTimerLocked() {
        idleTimer?.cancel()
        idleTimer = nil
    }
    
    private func resetIdleTimer() {
        lock.withLock {
            cancelIdleTimerLocked()
            
            guard idleUnloadSeconds > 0 else { return }
            
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + idleUnloadSeconds)
            timer.setEventHandler { [weak self] in
                self?.unload()
            }
            idleTimer = timer
            timer.resume()
        }
    }
    
    public func loadIfNeeded() throws {
        try lock.withLock {
            if isUnderMemoryPressureLocked {
                _isLoaded = false
                cancelIdleTimerLocked()
                throw MLXProviderError.memoryPressureRefused
            }
        }
        
        let alreadyLoaded = lock.withLock { _isLoaded }
        if alreadyLoaded { return }
        
        // Runtime probe runs outside the lock so it never blocks other callers on the NSLock.
        if customRunner == nil {
            try ensureRuntimeAvailable()
        }
        
        try lock.withLock {
            if isUnderMemoryPressureLocked {
                _isLoaded = false
                cancelIdleTimerLocked()
                throw MLXProviderError.memoryPressureRefused
            }
            _isLoaded = true
        }
    }
    
    /// True when the Hugging Face hub cache already holds this model, so no download is needed.
    static func isModelCached(_ modelID: String) -> Bool {
        let hubRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
        let repoDir = "models--" + modelID.replacingOccurrences(of: "/", with: "--")
        let snapshots = hubRoot.appendingPathComponent(repoDir).appendingPathComponent("snapshots", isDirectory: true)
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: snapshots.path)) ?? []
        return !entries.isEmpty
    }
    
    private func ensureRuntimeAvailable() throws {
        let which = try Self.runSubprocess(path: "/usr/bin/env", arguments: ["which", "mlx_lm.generate"], timeout: 10)
        if which.status == 0 && !which.timedOut { return }
        
        let probe = try Self.runSubprocess(path: "/usr/bin/env", arguments: ["python3", "-c", "import mlx_lm"], timeout: 30)
        if probe.status != 0 || probe.timedOut {
            throw MLXProviderError.runtimeUnavailable("mlx_lm python package or mlx_lm.generate executable not found in PATH.")
        }
    }
    
    public func generate(prompt: String, context: ModelExecutionContext = ModelExecutionContext()) async throws -> ModelResponse {
        try loadIfNeeded()
        
        let content: String
        do {
            if let runner = customRunner {
                content = try await runner(modelID, prompt, context)
            } else {
                var args = ["python3", "-m", "mlx_lm.generate", "--model", modelID, "--prompt", prompt]
                if let maxTokens = context.maxTokens {
                    args.append(contentsOf: ["--max-tokens", String(maxTokens)])
                }
                let timeout = Self.isModelCached(modelID) ? Self.generateTimeout : Self.firstRunDownloadTimeout
                let output = try await Task.detached(priority: .utility) {
                    try Self.runSubprocess(path: "/usr/bin/env", arguments: args, timeout: timeout)
                }.value
                
                if output.timedOut {
                    throw MLXProviderError.executionFailed("mlx_lm.generate timed out after \(Int(timeout))s")
                }
                if output.status != 0 {
                    let errStr = String(data: output.stderr, encoding: .utf8) ?? "Unknown error"
                    throw MLXProviderError.executionFailed(errStr)
                }
                content = String(data: output.stdout, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
        } catch let mlxErr as MLXProviderError {
            throw mlxErr
        } catch {
            throw MLXProviderError.executionFailed(error.localizedDescription)
        }
        
        resetIdleTimer()
        
        let detailsText = "on-demand 4-bit (~850 MB model, auto-unload \(Int(idleUnloadSeconds))s)"
        let badge = HUDTurnBadge(
            label: "local mlx",
            provider: name,
            modelID: modelID,
            isLocal: true,
            details: detailsText
        )
        
        return ModelResponse(
            content: content,
            toolCalls: [],
            usage: nil,
            providerName: name,
            modelID: modelID,
            isLocal: true,
            badge: badge
        )
    }
    
    public func stream(prompt: String, context: ModelExecutionContext = ModelExecutionContext()) -> AsyncThrowingStream<String, Error> {
        return AsyncThrowingStream { continuation in
            Task {
                do {
                    let response = try await generate(prompt: prompt, context: context)
                    continuation.yield(response.content)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }
    
    // MARK: - Subprocess helper
    
    struct SubprocessOutput {
        let status: Int32
        let stdout: Data
        let stderr: Data
        let timedOut: Bool
    }
    
    /// Runs a child process, draining stdout and stderr concurrently so a chatty child can never
    /// block on a full pipe buffer, and terminates it if it exceeds `timeout`.
    static func runSubprocess(path: String, arguments: [String], timeout: TimeInterval) throws -> SubprocessOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        
        let outBox = SubprocessDataBox()
        let errBox = SubprocessDataBox()
        let drain = DispatchGroup()
        drain.enter()
        DispatchQueue.global(qos: .utility).async {
            outBox.set(outPipe.fileHandleForReading.readDataToEndOfFile())
            drain.leave()
        }
        drain.enter()
        DispatchQueue.global(qos: .utility).async {
            errBox.set(errPipe.fileHandleForReading.readDataToEndOfFile())
            drain.leave()
        }
        
        do {
            try process.run()
        } catch {
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
            throw error
        }
        // Close the parent's copies of the write ends so readers see EOF when the child exits.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        
        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            if exited.wait(timeout: .now() + 3) == .timedOut {
                // Child ignored SIGTERM; force-kill it so nothing outlives the timeout.
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 2)
            }
        }
        _ = drain.wait(timeout: .now() + 5)
        
        // terminationStatus is only defined once the process has exited; never read it from a running Process.
        let status: Int32 = process.isRunning ? -1 : process.terminationStatus
        return SubprocessOutput(
            status: status,
            stdout: outBox.value,
            stderr: errBox.value,
            timedOut: timedOut
        )
    }
}

private final class SubprocessDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()
    
    func set(_ data: Data) {
        lock.withLock { storage = data }
    }
    
    var value: Data {
        lock.withLock { storage }
    }
}
