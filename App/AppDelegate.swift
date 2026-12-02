import AppKit
import SwiftUI
import Foundation
import CoreServices
import Speech
import AVFoundation
import ServiceManagement
import PearlCore
import PearlTools
import PearlVoice
import PearlMemory

public final class AppDelegate: NSObject, NSApplicationDelegate {
    public static weak var shared: AppDelegate?
    
    private var hudPanel: HUDPanel!
    private var statusController: StatusItemController!
    private var socketServer: UnixSocketServer!
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var settingsWindow: NSWindow?
    private var onboardingWindow: NSWindow?
    private let launchDate = Date()
    
    private struct PendingAutoLeave {
        let seconds: TimeInterval
        let dismissOnAppSwitch: Bool
    }
    private var pendingAutoLeave: PendingAutoLeave?
    
    /// One push-to-talk listening turn (SpeechRecognizerFactory engine plus endpointing).
    private let voice = VoiceTurnSession()
    private enum TurnState { case idle, listening, thinking, responding }
    private var turnState: TurnState = .idle
    /// Bumped whenever a response is superseded (new query, barge-in, cancel); stale callbacks are dropped.
    private var responseGeneration = 0
    /// Streamed-response bookkeeping for the current turn (main queue only).
    private var streamShownText = ""
    private var streamSpokenText = ""
    private var streamSpeaking = false
    private var streamLatestText: String?
    private var streamLastUIPush: TimeInterval = 0
    private var streamFlushWork: DispatchWorkItem?
    /// The in-flight turn's task. Cancelled by Escape, barge-in, a new query and the thinking watchdog.
    private var turnTask: Task<Void, Never>?
    /// "Still working on it…" after `thinkingProgressDelay`, and the give-up watchdog after `thinkingTimeout`.
    private var thinkingProgressWork: DispatchWorkItem?
    private var thinkingWatchdogWork: DispatchWorkItem?
    /// Conversation session shared by a question and its follow-ups. A fresh question starts a new one.
    private var hudSessionID = UUID().uuidString
    /// True when the current or last turn came from the microphone, so its follow-up window listens too.
    private var lastTurnWasVoice = false
    /// Follow-up microphone: closes after `followUpNoSpeechTimeout` if no speech is heard.
    private var followUpMicWork: DispatchWorkItem?
    private var followUpSpeechHeard = false
    private static let thinkingProgressDelay: TimeInterval = 6
    private static let thinkingTimeout: TimeInterval = 45
    private static let followUpWindowSeconds: TimeInterval = 8
    private static let followUpNoSpeechTimeout: TimeInterval = 5
    private var lastAutomationRequestAt: Date?
    private static let automationRequestCooldown: TimeInterval = 30
    
    // MARK: - Structured IPC JSON Payloads for `tools`
    
    private struct ToolSummaryPayload: Codable {
        let name: String
        let description: String
        let tier: Int
        let tierLabel: String
        let isReversible: Bool
        let requiresConfirmation: Bool
        let supportsUndo: Bool
        let requiredTCC: [String]
        let nativeAssistantExposed: Bool
        let cliExposed: Bool
        let mcpExposed: Bool
        let registeredInCatalog: Bool
        let registeredInRegistry: Bool
    }
    
    private struct ToolsListPayload: Codable {
        let catalogCount: Int
        let registryCount: Int
        let totalCount: Int
        let tools: [ToolSummaryPayload]
    }
    
    private struct ToolInspectPayload: Codable {
        let name: String
        let description: String
        let tier: Int
        let tierLabel: String
        let registeredInCatalog: Bool
        let registeredInRegistry: Bool
        let hasMetadata: Bool
        let isReversible: Bool
        let requiresConfirmation: Bool
        let supportsUndo: Bool
        let timeoutSeconds: Double
        let requiredTCC: [String]
        let nativeAssistantExposed: Bool
        let cliExposed: Bool
        let mcpExposed: Bool
        let arguments: [ToolArgumentDescriptor]
    }
    
    private struct ToolsDoctorPayload: Codable {
        let isHealthy: Bool
        let catalogCount: Int
        let registryCount: Int
        let missingFromToolRegistry: [String]
        let missingFromCatalog: [String]
        let metadataWithoutImplementation: [String]
        let tierMismatches: [String]
        let descriptorMismatches: [String]
        let mcpViolations: [String]
    }
    
    public func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        NSApplication.shared.setActivationPolicy(.accessory)
        
        let config = PearlConfig.load()
        // Spend caps from config.json apply from launch, not only after Settings is saved.
        SpendCapTracker.shared.apply(config)
        
        // 1. Initialize pre-created floating HUD pill
        hudPanel = HUDPanel()
        hudPanel.onTextInputOpened = { [weak self] in
            self?.stopVoiceActivity()
            AudioPipelineService.shared.enterStandby()
        }
        hudPanel.hudView.onSubmitTextQuery = { [weak self] text in
            self?.submitHUDTextQuery(text)
        }
        // Escape: cancels the in-flight turn and speech, or asks before stopping an agent run.
        hudPanel.onEscapePressed = { [weak self] in
            self?.handleHUDEscape()
        }
        // Hiding the HUD (auto-leave, Escape, hotkey) also closes the microphone of a follow-up.
        hudPanel.onHide = { [weak self] in
            self?.handleHUDHidden()
        }
        // macOS Services ("Ask Pearl", "Summarize with Pearl") from Info.plist NSServices.
        PearlServicesProvider.install(
            askPearl: { [weak self] prefill in
                guard let self else { return }
                self.hudPanel.hudView.commandTextField.stringValue = prefill
                self.hudPanel.setTextInputExpanded(true)
                if let editor = self.hudPanel.hudView.commandTextField.currentEditor() {
                    editor.selectedRange = NSRange(location: (prefill as NSString).length, length: 0)
                }
            },
            summarize: { [weak self] utterance in
                self?.submitHUDTextQuery(utterance)
            }
        )
        // Settings → Appearance → "Preview HUD" flashes the capsule so position/size can be checked.
        NotificationCenter.default.addObserver(forName: .pearlPreviewHUD, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Never replace a pending confirmation banner with a preview pill.
                guard !self.hudPanel.hasPendingConfirmation else { return }
                self.hudPanel.showPill(text: "Pearl standing by", thinking: false)
                self.hudPanel.scheduleAutoLeave(after: 3.0, dismissOnAppSwitch: false)
            }
        }

        // 1b. Agent (v4): one run at a time, driven by the HUD plan card.
        if let journal = try? AgentJournal() {
            let hud = hudPanel!
            MainActor.assumeIsolated {
                AgentController.install(AgentController(hud: hud, journal: journal))
            }
            // Offer (never auto-resume) an unfinished run after the HUD has settled.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                await AgentController.shared?.offerUnfinishedRunOnLaunch()
            }
        } else {
            NSLog("[Pearl] Agent journal unavailable; agent mode is off for this launch.")
        }

        // 2. Setup Menu Bar Status Item
        statusController = StatusItemController()
        statusController.onToggleHUD = { [weak self] in
            self?.toggleHUD()
        }
        statusController.onSettingsRequested = { [weak self] in
            self?.openSettings()
        }
        statusController.onOnboardingRequested = { [weak self] in
            self?.openOnboarding()
        }
        statusController.onQuitRequested = {
            NSApplication.shared.terminate(nil)
        }
        statusController.setup()

        // First run: auto-open onboarding until it has been completed once.
        if !UserDefaults.standard.bool(forKey: "pearl.onboardingCompleted") {
            DispatchQueue.main.async { [weak self] in
                self?.openOnboarding()
            }
        }

        // 3. Register Global Carbon Hotkey (Ctrl+Opt+Space)
        CarbonHotkeyManager.shared.onHotKeyTriggered = { [weak self] in
            DispatchQueue.main.async {
                self?.toggleHUD()
            }
        }
        CarbonHotkeyManager.shared.registerDefaultHotkey()
        // Ctrl+Opt+. stops any agent task at once (KillSwitch + run stop).
        CarbonHotkeyManager.shared.registerAgentKillHotkey {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let agent = AgentController.shared {
                        agent.emergencyStop()
                    } else {
                        KillSwitch.shared.trigger(reason: "Ctrl+Opt+. pressed")
                    }
                }
            }
        }

        // Push-to-talk capture failures surface on the HUD instead of being swallowed.
        PushToTalkController.shared.onCaptureFailed = { [weak self] _ in
            DispatchQueue.main.async {
                self?.hudPanel.showPill(text: "Microphone unavailable", thinking: false)
                self?.hudPanel.scheduleAutoLeave(after: 3.0, dismissOnAppSwitch: true)
            }
        }

        // 4. Register Native Typed Tools, Revalidate Folder Bookmarks & Bind Memory Provider
        registerNativeTools()
        AssistantPipeline.shared.memoryProvider = PearlMemoryProvider.shared
        // Re-arm countdown timers that were running when Pearl last quit; overdue ones alert now.
        // Fallback for timers whose OS notification is not armed (permission denied or still undecided):
        // show the HUD and play a sound at the finish time.
        TimerService.shared.onFallbackAlert = { timer in
            DispatchQueue.main.async {
                NSSound(named: NSSound.Name("Glass"))?.play()
                let label = timer.label.isEmpty ? "Timer finished" : "\(timer.label) is done"
                AppDelegate.shared?.hudPanel.showPill(text: label, thinking: false)
                AppDelegate.shared?.hudPanel.scheduleAutoLeave(after: 6.0, dismissOnAppSwitch: false)
            }
        }
        Task { await TimerService.shared.resumeIfNeeded() }
        
        // 5. Sync Login Item preference safely when running from a bundled .app
        if config.launchAtLoginEnabled && Bundle.main.bundleURL.pathExtension == "app" {
            let result = AppDelegate.setLaunchAtLogin(true)
            if case .failure(let error) = result {
                NSLog("[Pearl] Login item registration notice: %@", error.localizedDescription)
            }
        }
        
        // 6. Voice pipeline: turn session (factory engine + endpointing), TTS callbacks, stored voice preferences
        VoicePreferences.applyToRuntime()
        voice.onLevel = { [weak self] level in
            DispatchQueue.main.async {
                self?.hudPanel.setVoiceLevel(Double(level))
                self?.noteFollowUpSpeech(level)
            }
        }
        voice.onFinal = { [weak self] transcript in
            DispatchQueue.main.async {
                self?.handleVoiceFinal(transcript)
            }
        }
        voice.onError = { [weak self] error in
            NSLog("[Pearl] Speech recognizer notice: %@", error.localizedDescription)
            // Keep whatever was heard; an empty turn returns to standby.
            DispatchQueue.main.async {
                self?.voice.complete()
            }
        }

        SpeechSynthesizerService.shared.onSpeakingLevel = { [weak self] level in
            DispatchQueue.main.async {
                self?.hudPanel.setVoiceLevel(Double(level))
            }
        }
        SpeechSynthesizerService.shared.onPlaybackFinished = { [weak self] in
            DispatchQueue.main.async {
                guard let self = self else { return }
                // Playback stopped by a new turn (barge-in, typed query) must not touch that turn's HUD.
                guard self.turnState == .idle else { return }
                self.hudPanel.setVoicePhase(.idle)
                if let pending = self.pendingAutoLeave {
                    self.pendingAutoLeave = nil
                    if pending.seconds > 0 {
                        self.beginFollowUp(seconds: max(Self.followUpWindowSeconds, pending.seconds), listen: self.lastTurnWasVoice)
                    }
                } else if !self.hudPanel.hudView.isConfirmationActive {
                    self.beginFollowUp(seconds: Self.followUpWindowSeconds, listen: self.lastTurnWasVoice)
                }
            }
        }
        
        BargeInController.shared.onBargeInTriggered = { [weak self] in
            DispatchQueue.main.async {
                self?.hudPanel.showPill(text: "Listening...", thinking: false)
            }
        }
        
        // Request speech & audio permissions asynchronously if needed
        SFSpeechRecognizer.requestAuthorization { status in
            NSLog("[Pearl] Speech recognition authorization status: %ld", status.rawValue)
        }
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            NSLog("[Pearl] Audio capture granted: %d", granted)
        }
        
        // 7. Setup Unix Domain Socket Server for CLI
        socketServer = UnixSocketServer(socketPath: config.socketPath)
        socketServer.onCommandHandler = { [weak self] request in
            guard let self = self else {
                return IPCResponse(id: request.id, success: false, message: "Server shutting down")
            }
            return await self.handleIPCRequest(request)
        }
        
        do {
            try socketServer.start()
            NSLog("[Pearl] IPC socket server listening on %@", config.socketPath)
        } catch {
            NSLog("[Pearl] Failed to start IPC socket server: %@", error.localizedDescription)
        }
        
        // 8. Memory Pressure Warning Source
        let memSource = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        memSource.setEventHandler { [weak self] in
            let mask = memSource.mask
            NSLog("[Pearl] Memory pressure event received: %@", String(describing: mask))
            if mask.contains(.warning) || mask.contains(.critical) {
                self?.handleMemoryPressure()
            }
        }
        memSource.resume()
        memoryPressureSource = memSource
        
        // 9. V3.3 Skill, Recipe, Persona & Global KillSwitch Wiring
        if let savedMode = PersonaMode(rawValue: config.activePersona.lowercased()) {
            PersonaEngine.shared.setMode(savedMode)
        }
        RecipeEngine.shared.ensureSeeded()
        Task {
            try? await SkillEngine.shared.seedDefaultSkillsIfEmpty()
        }
        _ = KillSwitch.shared.onTrigger { [weak self] _ in
            DispatchQueue.main.async {
                self?.stopVoiceActivity()
                AudioPipelineService.shared.enterStandby()
                self?.hudPanel?.showPill(text: "Aborted", thinking: false, tierBadge: "kill switch", isLocal: true)
                self?.hudPanel?.scheduleAutoLeave(after: 2.0, dismissOnAppSwitch: true)
            }
        }
        
        AssistantPipeline.shared.prewarm()
        
        NSLog("[Pearl] v%@ initialized successfully. Resident memory footprint ready.", PearlConfig.currentVersion)
    }
    
    public func applicationWillTerminate(_ notification: Notification) {
        CarbonHotkeyManager.shared.unregisterHotkey()
        socketServer?.stop()
        memoryPressureSource?.cancel()
    }
    
    // MARK: - Login Item Management (SMAppService)
    
    public static func setLaunchAtLogin(_ enabled: Bool) -> Result<SMAppService.Status, Error> {
        let service = SMAppService.mainApp
        do {
            if enabled {
                if service.status != .enabled {
                    try service.register()
                }
            } else {
                if service.status == .enabled || service.status == .requiresApproval {
                    try service.unregister()
                }
            }
            return .success(service.status)
        } catch {
            NSLog("[Pearl] SMAppService launch-at-login update failed: %@", error.localizedDescription)
            return .failure(error)
        }
    }
    
    public static var currentLaunchAtLoginStatus: SMAppService.Status {
        return SMAppService.mainApp.status
    }
    
    // MARK: - Startup Tool & Bookmark Registration
    
    private func registerNativeTools() {
        PearlToolsRegistry.registerAll(into: ToolRegistry.shared, catalog: CentralToolCatalog.shared)
        CentralToolCatalog.shared.registerDefaultCoreTools()
        let folderEntries = FilesystemPermissionManager.shared.revalidateBookmarks()
        NSLog("[Pearl] Registered %d tool(s); revalidated %d approved folder bookmark(s).",
              CentralToolCatalog.shared.allTools().count,
              folderEntries.count)
    }
    
    private func toggleHUD() {
        // While an agent task runs, the hotkey toggles its plan card and the "working" pill.
        let handledByAgent = MainActor.assumeIsolated { () -> Bool in
            guard let agent = AgentController.shared, agent.isRunning else { return false }
            agent.toggleCollapsed()
            return true
        }
        if handledByAgent { return }
        // Hotkey while Pearl is speaking or answering: barge in, stop speech and listen again.
        if SpeechSynthesizerService.shared.speaking || turnState == .responding {
            stopVoiceActivity()
            beginListening()
            return
        }
        if hudPanel.isPillVisible {
            stopVoiceActivity()
            AudioPipelineService.shared.enterStandby()
            hudPanel.hidePill()
        } else {
            beginListening()
        }
    }
    
    private func beginListening() {
        AssistantPipeline.shared.prewarm()
        turnState = .listening
        hudPanel.showPill(text: "Listening...", thinking: false)
        hudPanel.setVoicePhase(.listening)
        hudPanel.setVoiceLevel(0.05)
        VoiceCues.playStart()
        do {
            try voice.start()
        } catch {
            NSLog("[Pearl] Failed to start live speech: %@", error.localizedDescription)
            turnState = .idle
            hudPanel.showPill(text: "Microphone unavailable", thinking: false)
            hudPanel.scheduleAutoLeave(after: 3.0, dismissOnAppSwitch: true)
        }
    }

    /// Stops listening and speech output, cancels the in-flight turn and supersedes any response still streaming.
    private func stopVoiceActivity() {
        responseGeneration += 1
        turnTask?.cancel()
        turnTask = nil
        cancelThinkingTimers()
        cancelFollowUpMic()
        voice.cancel()
        SpeechSynthesizerService.shared.stopPlayback()
        pendingAutoLeave = nil
        turnState = .idle
    }

    /// Escape on the HUD. An agent run asks "Stop the task?" first; otherwise the turn and speech stop and the HUD closes.
    private func handleHUDEscape() {
        let agentRunning = MainActor.assumeIsolated { AgentController.shared?.isRunning == true }
        if agentRunning {
            MainActor.assumeIsolated { AgentController.shared?.requestStopWithConfirmation() }
            return
        }
        stopVoiceActivity()
        AudioPipelineService.shared.enterStandby()
        hudPanel.hidePill()
    }

    /// The HUD closed: release the microphone if a follow-up was listening.
    private func handleHUDHidden() {
        guard turnState == .listening else { return }
        cancelFollowUpMic()
        voice.cancel()
        turnState = .idle
    }

    /// Follow-ups keep the current session; a fresh question starts a new one. Call before the turn starts.
    private func sessionIDForNewTurn() -> String {
        if !hudPanel.isFollowUpActive {
            hudSessionID = UUID().uuidString
        }
        return hudSessionID
    }

    // MARK: - Follow-up window

    /// After an answer, keeps the HUD open in the "Follow up…" state. Voice turns also open the microphone,
    /// which closes again after a short silence.
    private func beginFollowUp(seconds: TimeInterval, listen: Bool) {
        guard turnState == .idle, !hudPanel.hasPendingConfirmation, !hudPanel.hudView.isTextInputExpanded else { return }
        // Settings can turn the follow-up window off: the HUD then closes on the plain auto-leave timer.
        guard VoicePreferences.followUpWindowEnabled else {
            hudPanel.scheduleAutoLeave(after: seconds, dismissOnAppSwitch: true)
            return
        }
        hudPanel.beginFollowUpWindow(seconds: seconds)
        guard listen else { return }
        startFollowUpMic()
    }

    private func startFollowUpMic() {
        followUpSpeechHeard = false
        turnState = .listening
        do {
            try voice.start()
        } catch {
            NSLog("[Pearl] Follow-up microphone unavailable: %@", error.localizedDescription)
            turnState = .idle
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.turnState == .listening, !self.followUpSpeechHeard else { return }
            self.followUpMicWork = nil
            self.voice.cancel()
            self.turnState = .idle
        }
        followUpMicWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.followUpNoSpeechTimeout, execute: work)
    }

    /// Speech in the follow-up microphone cancels its no-speech timeout, so the turn can finish.
    private func noteFollowUpSpeech(_ level: Float) {
        guard turnState == .listening, followUpMicWork != nil, level > 0.12 else { return }
        followUpSpeechHeard = true
        followUpMicWork?.cancel()
        followUpMicWork = nil
    }

    private func cancelFollowUpMic() {
        followUpMicWork?.cancel()
        followUpMicWork = nil
        followUpSpeechHeard = false
    }

    // MARK: - Unified Voice & HUD Text Command Execution

    public func submitHUDTextQuery(_ text: String, confirmed: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // A question from a running agent task takes the typed answer first.
        let answeredByAgent = MainActor.assumeIsolated { AgentController.shared?.deliverTypedAnswer(trimmed) == true }
        if answeredByAgent { return }

        let sessionID = sessionIDForNewTurn()
        stopVoiceActivity()
        AudioPipelineService.shared.enterStandby()

        if routeToAgentIfNeeded(trimmed) { return }

        executeUtteranceOnHUD(
            trimmed,
            origin: .cli,
            sessionID: sessionID,
            userConfirmed: confirmed,
            freshConfirmationArgs: nil
        )
    }
    
    /// The turn session decided the user finished speaking.
    private func handleVoiceFinal(_ transcript: String) {
        guard turnState == .listening else { return }
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            turnState = .idle
            hudPanel.showPill(text: "Pearl standing by", thinking: false)
            hudPanel.scheduleAutoLeave(after: 3.0, dismissOnAppSwitch: true)
            return
        }
        VoiceCues.playStop()
        hudPanel.setVoicePhase(.thinking)
        handleVoiceUtterance(trimmed)
    }
    
    private func handleVoiceUtterance(_ utterance: String) {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let answeredByAgent = MainActor.assumeIsolated { AgentController.shared?.deliverTypedAnswer(trimmed) == true }
        if answeredByAgent {
            turnState = .idle
            return
        }
        if routeToAgentIfNeeded(trimmed) { return }

        executeUtteranceOnHUD(
            trimmed,
            origin: .voice,
            sessionID: sessionIDForNewTurn(),
            userConfirmed: false,
            freshConfirmationArgs: nil
        )
    }
    
    /// Starts an agent run when the deterministic router does not handle the utterance and it is a multi-step
    /// device task. Returns true when the agent took it, so the chat pipeline is skipped.
    private func routeToAgentIfNeeded(_ utterance: String) -> Bool {
        guard AgentSettings.isEnabled else { return false }
        guard AgentIntentDetector.isAgentTask(utterance) else { return false }
        guard DeterministicRouter.shared.resolve(utterance: utterance) == nil else { return false }
        let started = MainActor.assumeIsolated { () -> Bool in
            guard let agent = AgentController.shared else { return false }
            _ = agent.start(goal: utterance)
            return true
        }
        if started { turnState = .idle }
        return started
    }

    private func executeUtteranceOnHUD(
        _ utterance: String,
        origin: RequestOrigin,
        sessionID: String = "default",
        userConfirmed: Bool = false,
        freshConfirmationArgs: [String: String]? = nil
    ) {
        responseGeneration += 1
        let generation = responseGeneration
        turnState = .thinking
        lastTurnWasVoice = origin == .voice
        resetStreamState()
        turnTask?.cancel()
        cancelThinkingTimers()
        DispatchQueue.main.async { [weak self] in
            self?.hudPanel.showPill(text: "Thinking...", thinking: true)
        }
        armThinkingTimers(generation: generation)

        turnTask = Task { [weak self] in
            guard let self = self else { return }
            let request = AssistantRequest(
                utterance: utterance,
                origin: origin,
                sessionID: sessionID,
                userConfirmed: userConfirmed,
                freshConfirmationArgs: freshConfirmationArgs
            )
            let speakAloud = origin == .voice
            let response = await AssistantPipeline.shared.processStreaming(request: request) { partial in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        AppDelegate.shared?.handleStreamPartial(partial, generation: generation, speakAloud: speakAloud)
                    }
                }
            }

            await MainActor.run {
                guard generation == self.responseGeneration else { return }
                self.cancelThinkingTimers()
                self.streamFlushWork?.cancel()
                self.streamFlushWork = nil
                self.streamLatestText = nil
                // The turn is over before its answer is shown, so the follow-up window may start listening.
                self.turnState = .idle
                self.turnTask = nil
                self.presentResponseOnHUD(
                    utterance: utterance,
                    response: response,
                    origin: origin,
                    sessionID: sessionID,
                    wasConfirmedRetry: userConfirmed,
                    streamedSpeech: self.streamSpeaking
                )
                // Close the speech stream after the auto-leave is armed, so playback end picks it up.
                if self.streamSpeaking {
                    SpeechSynthesizerService.shared.finishStreaming()
                }
                self.streamSpeaking = false
            }
        }
    }
    
    // MARK: - Thinking progress and watchdog

    /// While a turn is thinking: "Still working on it…" after 6 s, and after 45 s the turn is given up.
    /// Giving up supersedes the turn, so a late answer is dropped.
    private func armThinkingTimers(generation: Int) {
        let progress = DispatchWorkItem { [weak self] in
            guard let self, generation == self.responseGeneration, self.turnState == .thinking else { return }
            self.hudPanel.showPill(text: "Still working on it…", thinking: true)
        }
        thinkingProgressWork = progress
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.thinkingProgressDelay, execute: progress)

        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, generation == self.responseGeneration, self.turnState == .thinking else { return }
            self.responseGeneration += 1
            self.turnTask?.cancel()
            self.turnTask = nil
            self.cancelThinkingTimers()
            self.resetStreamState()
            self.turnState = .idle
            self.hudPanel.showPill(text: "That took too long — try again or rephrase.", thinking: false)
            self.hudPanel.scheduleAutoLeave(after: 8.0, dismissOnAppSwitch: true)
        }
        thinkingWatchdogWork = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.thinkingTimeout, execute: watchdog)
    }

    private func cancelThinkingTimers() {
        thinkingProgressWork?.cancel()
        thinkingProgressWork = nil
        thinkingWatchdogWork?.cancel()
        thinkingWatchdogWork = nil
    }

    // MARK: - Streaming response

    private func resetStreamState() {
        streamFlushWork?.cancel()
        streamFlushWork = nil
        streamShownText = ""
        streamSpokenText = ""
        streamSpeaking = false
        streamLatestText = nil
        streamLastUIPush = 0
    }

    /// Partial answer text (cumulative), delivered on the main queue. The HUD is throttled to about 20 Hz;
    /// only the newly appended text is fed to speech.
    private func handleStreamPartial(_ text: String, generation: Int, speakAloud: Bool) {
        guard generation == responseGeneration else { return }
        guard !text.isEmpty else { return }

        if turnState != .responding {
            turnState = .responding
            hudPanel.setVoicePhase(.speaking)
        }

        if speakAloud && VoicePreferences.speakResponses {
            if text.hasPrefix(streamSpokenText) {
                let delta = String(text.dropFirst(streamSpokenText.count))
                if !delta.isEmpty {
                    streamSpeaking = true
                    SpeechSynthesizerService.shared.speakStreaming(append: delta)
                }
            }
            // A rewritten (non-prefix) partial is not spoken again; the baseline moves to it.
            streamSpokenText = text
        }

        streamLatestText = text
        let now = ProcessInfo.processInfo.systemUptime
        let interval: TimeInterval = 0.05
        if now - streamLastUIPush >= interval {
            pushStreamedText(now: now)
        } else if streamFlushWork == nil {
            let work = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.streamFlushWork = nil
                self.pushStreamedText(now: ProcessInfo.processInfo.systemUptime)
            }
            streamFlushWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (interval - (now - streamLastUIPush)), execute: work)
        }
    }

    private func pushStreamedText(now: TimeInterval) {
        guard let text = streamLatestText, text != streamShownText else { return }
        streamShownText = text
        streamLastUIPush = now
        hudPanel.showStreamingResponse(text)
    }
    
    @MainActor
    private func presentResponseOnHUD(
        utterance: String,
        response: AssistantResponse,
        origin: RequestOrigin,
        sessionID: String = "default",
        wasConfirmedRetry: Bool = false,
        streamedSpeech: Bool = false
    ) {
        let historyLabel = wasConfirmedRetry ? "Confirmed: \(utterance)" : utterance
        hudPanel.recordTurn(
            userUtterance: historyLabel,
            assistantResponse: response.responseText,
            badgeLabel: response.badge.label,
            isLocal: response.badge.isLocal,
            latencyMs: response.latencyMs
        )
        
        let isConfirmation = response.requiresConfirmation ||
            response.responseText.localizedCaseInsensitiveContains("confirmation required") ||
            response.responseText.localizedCaseInsensitiveContains("user confirmation required")
        
        let decision = response.outputDecision ?? OutputDirector.shared.decide(
            responseText: response.responseText,
            speechText: response.spokenText ?? response.speechText,
            origin: origin,
            requiresConfirmation: isConfirmation
        )
        
        let speakAllowed = VoicePreferences.speakResponses
        let speakRequested = (decision.mode == .speakFull || decision.mode == .speakSummaryAndHUD)
            && !(decision.spokenText ?? "").isEmpty
        
        if isConfirmation || decision.autoLeaveSeconds == 0 {
            let toolName = response.confirmationToolName ?? (response.badge.modelID.isEmpty ? "Action" : response.badge.modelID)
            let tierLabel = resolvedTierLabel(forToolNamed: toolName)
            let confirmationPrompt = formatConfirmationPrompt(response: response, toolName: toolName)
            let pendingArgs = response.confirmationArguments
            
            hudPanel.showConfirmation(
                toolName: toolName,
                prompt: confirmationPrompt,
                tier: tierLabel,
                onConfirm: { [weak self] in
                    self?.executeUtteranceOnHUD(
                        utterance,
                        origin: origin,
                        sessionID: sessionID,
                        userConfirmed: true,
                        freshConfirmationArgs: pendingArgs
                    )
                },
                onCancel: { [weak self] in
                    guard let self = self else { return }
                    self.hudPanel.showPill(text: "Action cancelled", thinking: false)
                    self.hudPanel.scheduleAutoLeave(after: 2.0, dismissOnAppSwitch: true)
                }
            )
            
            if streamedSpeech {
                pendingAutoLeave = PendingAutoLeave(seconds: 0, dismissOnAppSwitch: false)
            } else if speakAllowed, speakRequested, let spoken = decision.spokenText {
                pendingAutoLeave = PendingAutoLeave(
                    seconds: 0,
                    dismissOnAppSwitch: false
                )
                SpeechSynthesizerService.shared.speak(text: spoken)
            }
        } else {
            hudPanel.showPill(
                text: decision.hudText,
                thinking: false,
                tierBadge: response.badge.label,
                isLocal: response.badge.isLocal
            )
            
            let effectiveLeaveSeconds: TimeInterval = response.needsClarification
                ? max(decision.autoLeaveSeconds, 10.0)
                : decision.autoLeaveSeconds
            
            if streamedSpeech {
                // The answer was already spoken as it streamed; playback end runs the auto-leave.
                pendingAutoLeave = PendingAutoLeave(
                    seconds: effectiveLeaveSeconds,
                    dismissOnAppSwitch: decision.dismissOnAppSwitch
                )
            } else if speakAllowed, speakRequested, let spoken = decision.spokenText {
                pendingAutoLeave = PendingAutoLeave(
                    seconds: effectiveLeaveSeconds,
                    dismissOnAppSwitch: decision.dismissOnAppSwitch
                )
                SpeechSynthesizerService.shared.speak(text: spoken)
            } else {
                // Typed or silent answer: the follow-up window stays open, and voice turns also listen.
                beginFollowUp(
                    seconds: max(Self.followUpWindowSeconds, effectiveLeaveSeconds),
                    listen: origin == .voice
                )
            }
        }
    }
    
    private func resolvedTierLabel(forToolNamed toolName: String) -> String {
        if let meta = CentralToolCatalog.shared.metadata(for: toolName) {
            return "T\(meta.tier.rawValue)"
        }
        if let tool = CentralToolCatalog.shared.tool(named: toolName) ?? ToolRegistry.shared.tool(named: toolName) {
            return "T\(tool.tier.rawValue)"
        }
        return "T2"
    }
    
    private func formatConfirmationPrompt(response: AssistantResponse, toolName: String) -> String {
        let args = response.confirmationArguments ?? [:]
        var targetSummary: String? = nil
        
        if let src = args["source"], let dst = args["destination"], !src.isEmpty, !dst.isEmpty {
            targetSummary = "\(src) → \(dst)"
        } else if let path = args["path"], !path.isEmpty {
            targetSummary = path
        } else if let filename = args["filename"], !filename.isEmpty {
            targetSummary = filename
        } else if let to = args["to"], !to.isEmpty {
            if let subject = args["subject"], !subject.isEmpty {
                targetSummary = "To: \(to) — \(subject)"
            } else {
                targetSummary = "To: \(to)"
            }
        } else if let url = args["url"], !url.isEmpty {
            targetSummary = url
        } else if let name = args["name"], !name.isEmpty {
            targetSummary = name
        } else if let title = args["title"], !title.isEmpty {
            targetSummary = title
        } else if let id = args["id"], !id.isEmpty {
            targetSummary = id
        }
        
        let rawReason = (response.confirmationReason ?? response.responseText)
            .replacingOccurrences(of: "Confirmation required: ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        
        if let target = targetSummary {
            if rawReason.localizedCaseInsensitiveContains(target) {
                return rawReason
            }
            return rawReason.isEmpty ? target : "\(target) — \(rawReason)"
        }
        return rawReason.isEmpty ? "Confirm \(toolName)" : rawReason
    }
    
    private func handleMemoryPressure() {
        MLXProvider.shared.setMemoryPressure(active: true)
        hudPanel?.hidePill()
        AudioPipelineService.shared.enterStandby()
    }
    
    private func openSettings() {
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 680, height: 640),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.contentMinSize = NSSize(width: 640, height: 560)
            window.center()
            window.title = "Pearl Settings"
            window.contentView = NSHostingView(rootView: SettingsView())
            window.isReleasedWhenClosed = false
            settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
    
    private func openOnboarding() {
        if onboardingWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 620, height: 540),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.contentMinSize = NSSize(width: 620, height: 540)
            window.center()
            window.title = "Welcome to Pearl"
            let view = OnboardingView(onFinish: { [weak self] in
                UserDefaults.standard.set(true, forKey: "pearl.onboardingCompleted")
                self?.onboardingWindow?.close()
            })
            window.contentView = NSHostingView(rootView: view)
            window.isReleasedWhenClosed = false
            // Closing the window (Finish or the close button) saves pending choices, then announces the close.
            NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    OnboardingViewModel.shared.saveIfNeeded()
                    NotificationCenter.default.post(name: .pearlOnboardingClosed, object: nil)
                }
            }
            onboardingWindow = window
        }
        onboardingWindow?.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
    
    // MARK: - Unix Socket IPC Handler
    
    private func handleIPCRequest(_ req: IPCRequest) async -> IPCResponse {
        var timebaseInfo = mach_timebase_info()
        mach_timebase_info(&timebaseInfo)
        let start = mach_continuous_time()
        
        let cmd = req.command.lowercased()
        var responseMessage = ""
        var responseData: [String: String] = [:]
        var isSuccess = true
        
        switch cmd {
        case "ping":
            responseMessage = "PONG"
            let uptime = Int(Date().timeIntervalSince(launchDate))
            responseData["uptime_seconds"] = "\(uptime)"
            responseData["pid"] = "\(getpid())"
            responseData["version"] = PearlConfig.currentVersion
            responseData["persona"] = PersonaEngine.shared.activeMode.rawValue
            
        case "status":
            let isVisible = await MainActor.run { hudPanel.isPillVisible }
            let frontmostApp = NSWorkspace.shared.frontmostApplication?.localizedName ?? "Unknown"
            responseMessage = "Pearl Daemon Status"
            responseData["hud_visible"] = "\(isVisible)"
            responseData["frontmost_app"] = frontmostApp
            responseData["pid"] = "\(getpid())"
            responseData["version"] = PearlConfig.currentVersion
            responseData["hotkey"] = "Ctrl+Opt+Space"
            
        case "show":
            let text = req.arguments?["text"] ?? "Pearl standing by"
            await MainActor.run {
                hudPanel.showPill(text: text, thinking: false)
            }
            responseMessage = "HUD panel shown"
            
        case "hide":
            await MainActor.run {
                hudPanel.hidePill()
            }
            responseMessage = "HUD panel hidden"
            
        case "ask", "execute":
            let query = req.arguments?["query"] ?? req.arguments?["utterance"] ?? ""
            let sessionID = req.arguments?["sessionID"] ?? req.arguments?["session_id"] ?? "default"
            // SECURITY: socket clients are untrusted local processes. They must never
            // self-approve confirmations, so userConfirmed is always false and any
            // client-supplied confirmation args are ignored. Human approval happens only
            // through the HUD confirmation banner (presentResponseOnHUD -> executeUtteranceOnHUD).
            let userConfirmed = false
            let freshArgs: [String: String]? = nil

            let assistantReq = AssistantRequest(
                utterance: query,
                origin: .cli,
                sessionID: sessionID,
                userConfirmed: userConfirmed,
                freshConfirmationArgs: freshArgs
            )
            let assistantResp = await AssistantPipeline.shared.process(request: assistantReq)
            responseMessage = assistantResp.requiresConfirmation
                ? "This action needs confirmation in the Pearl HUD."
                : assistantResp.responseText
            isSuccess = assistantResp.success

            responseData["requiresConfirmation"] = assistantResp.requiresConfirmation ? "true" : "false"
            responseData["needsClarification"] = assistantResp.needsClarification ? "true" : "false"
            if let toolName = assistantResp.confirmationToolName, !toolName.isEmpty {
                responseData["confirmationToolName"] = toolName
            }
            if let reason = assistantResp.confirmationReason, !reason.isEmpty {
                responseData["confirmationReason"] = reason
            }
            if let confirmArgs = assistantResp.confirmationArguments,
               let encoded = try? JSONEncoder().encode(confirmArgs),
               let jsonStr = String(data: encoded, encoding: .utf8) {
                responseData["confirmationArgumentsJSON"] = jsonStr
            }
            
            await MainActor.run {
                self.presentResponseOnHUD(
                    utterance: query,
                    response: assistantResp,
                    origin: .cli,
                    sessionID: sessionID,
                    wasConfirmedRetry: userConfirmed
                )
            }
            
        case "agent_start":
            let goal = (req.arguments?["goal"] ?? req.arguments?["query"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let outcome = await MainActor.run { () -> String? in
                AgentController.shared?.start(goal: goal)
            }
            responseMessage = outcome ?? "Agent mode is not available."
            isSuccess = outcome != nil && (outcome?.hasPrefix("Started") == true || outcome?.hasPrefix("A task is already") == true)
            responseData["status"] = await MainActor.run { AgentController.shared?.statusDescription ?? "unavailable" }

        case "agent_stop":
            let outcome = await MainActor.run { () -> String in
                guard let agent = AgentController.shared, agent.isRunning else { return "No task is running." }
                agent.stop()
                return "Stopping the current task."
            }
            responseMessage = outcome
            responseData["status"] = await MainActor.run { AgentController.shared?.statusDescription ?? "unavailable" }

        case "agent_status":
            responseMessage = await MainActor.run { AgentController.shared?.statusDescription ?? "unavailable" }
            responseData["status"] = responseMessage

        case "tools":
            let result = handleToolsIPC(arguments: req.arguments)
            isSuccess = result.success
            responseMessage = result.message
            for (k, v) in result.data {
                responseData[k] = v
            }
            
        case "toggle_history":
            await MainActor.run {
                self.hudPanel.toggleHistory()
            }
            responseMessage = "Conversation history toggled"
            
        case "confirm_tool":
            // SECURITY: socket clients must not define what gets approved (tool, prompt, args or utterance).
            // Confirmation banners are created by Pearl itself from the tool record during execution.
            isSuccess = false
            responseMessage = "confirm_tool is not available over IPC; confirmations are created by Pearl itself"
            
        case "quit":
            responseMessage = "Pearl daemon terminating"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                NSApplication.shared.terminate(nil)
            }
            
        case "brief", "briefing":
            do {
                let briefing = try await BriefingEngine.shared.generateMorningBriefing()
                responseMessage = briefing
            } catch {
                responseMessage = "Failed to generate briefing: \(error.localizedDescription)"
                isSuccess = false
            }
            
        case "remember":
            let factText = req.arguments?["fact"] ?? ""
            if !factText.isEmpty {
                do {
                    let store = try MemoryStore()
                    let gate = try LearningGate(store: store)
                    let (factId, _) = try await gate.explicitRemember(fact: factText, source: "user", trust: .trusted)
                    responseMessage = "Remembered: '\(factText)' (id: \(factId))"
                    responseData["id"] = factId
                } catch {
                    responseMessage = "Failed to remember: \(error.localizedDescription)"
                    isSuccess = false
                }
            } else {
                responseMessage = "Missing 'fact' argument"
                isSuccess = false
            }
            
        case "forget":
            let factId = req.arguments?["id"] ?? ""
            if !factId.isEmpty {
                do {
                    let store = try MemoryStore()
                    let gate = try LearningGate(store: store)
                    let removed = try await gate.forget(factId: factId)
                    if removed {
                        responseMessage = "Forgot fact \(factId)"
                    } else {
                        responseMessage = "Fact \(factId) not found"
                        isSuccess = false
                    }
                } catch {
                    responseMessage = "Failed to forget: \(error.localizedDescription)"
                    isSuccess = false
                }
            } else {
                responseMessage = "Missing 'id' argument"
                isSuccess = false
            }
            
        case "memory":
            let sub = req.arguments?["subcommand"] ?? "stats"
            do {
                let store = try MemoryStore()
                let gate = try LearningGate(store: store)
                let viewer = MemoryViewer(store: store, gate: gate)
                if sub == "export" {
                    let json = try await viewer.exportJSON()
                    responseMessage = json
                } else {
                    let stats = try await viewer.getStats()
                    responseMessage = "Memory Stats: \(stats.factCount) facts, \(stats.profileByteCount) profile bytes (\(stats.profileEstimatedTokens) tokens), \(stats.pendingProposalsCount) pending proposals (Schema v\(stats.schemaVersion))"
                    responseData["fact_count"] = "\(stats.factCount)"
                    responseData["profile_bytes"] = "\(stats.profileByteCount)"
                    responseData["schema_version"] = "\(stats.schemaVersion)"
                }
            } catch {
                responseMessage = "Memory operation failed: \(error.localizedDescription)"
                isSuccess = false
            }
            
        case "jobs":
            let sub = req.arguments?["subcommand"] ?? "list"
            let jobId = req.arguments?["id"] ?? ""
            do {
                if sub == "resume", !jobId.isEmpty {
                    let job = try await PlanExecutor.shared.resumeJob(id: jobId)
                    responseMessage = "Resumed job \(String(job.id.prefix(8))): status = \(job.status.rawValue) (\(job.currentStepIndex)/\(job.steps.count) steps)"
                } else if sub == "rollback", !jobId.isEmpty {
                    let count = try await PlanExecutor.shared.rollbackJob(id: jobId)
                    responseMessage = "Rolled back job \(String(jobId.prefix(8))): reverted \(count) step(s)."
                } else {
                    let jobs = try await JobStore.shared.listJobs()
                    if jobs.isEmpty {
                        responseMessage = "No plan jobs recorded."
                    } else {
                        let lines = jobs.prefix(15).map { j in
                            "• [\(j.status.rawValue)] \(j.goal) (\(j.currentStepIndex)/\(j.steps.count)) [ID: \(String(j.id.prefix(8)))]"
                        }
                        responseMessage = "Plan Jobs (\(jobs.count)):\n" + lines.joined(separator: "\n")
                    }
                }
            } catch {
                responseMessage = "Jobs operation failed: \(error.localizedDescription)"
                isSuccess = false
            }
            
        case "approvals":
            let sub = req.arguments?["subcommand"] ?? "list"
            let itemId = req.arguments?["id"] ?? ""
            do {
                if sub == "approve", !itemId.isEmpty {
                    let res = try await ApprovalQueue.shared.approve(id: itemId)
                    responseMessage = "Approved & executed \(itemId): \(res.message)"
                    isSuccess = res.success
                } else if sub == "deny", !itemId.isEmpty {
                    let item = try await ApprovalQueue.shared.deny(id: itemId)
                    responseMessage = "Denied approval '\(item.toolName)' [\(item.id)]"
                } else {
                    let pending = await ApprovalQueue.shared.listPending()
                    if pending.isEmpty {
                        responseMessage = "No pending approvals."
                    } else {
                        let lines = pending.map { p in
                            "• [\(p.tier)] \(p.toolName) (\(p.reason)) [ID: \(p.id)]"
                        }
                        responseMessage = "Pending Approvals (\(pending.count)):\n" + lines.joined(separator: "\n")
                    }
                }
            } catch {
                responseMessage = "Approvals operation failed: \(error.localizedDescription)"
                isSuccess = false
            }
            
        case "review":
            let sub = req.arguments?["subcommand"] ?? "list"
            let propId = req.arguments?["id"] ?? ""
            do {
                switch sub {
                case "show":
                    if let p = ProposalStore.shared.getProposal(id: propId) {
                        responseMessage = "Proposal \(p.id) [\(p.status.rawValue)] — \(p.title) (\(p.targetKind.rawValue): \(p.targetName).md)\nExplanation: \(p.explanation)\n\n```diff\n\(p.unifiedDiff())\n```"
                    } else {
                        responseMessage = "Proposal '\(propId)' not found."
                        isSuccess = false
                    }
                case "approve":
                    let approved = try ProposalStore.shared.approveProposal(id: propId)
                    SkillEngine.shared.invalidateIndex()
                    responseMessage = "Approved proposal '\(approved.id)' -> wrote \(approved.targetKind.rawValue)/\(approved.targetName).md"
                case "reject":
                    let rejected = try ProposalStore.shared.rejectProposal(id: propId)
                    responseMessage = "Rejected proposal '\(rejected.id)' (\(rejected.targetName))."
                default:
                    let pending = ProposalStore.shared.listPending()
                    if pending.isEmpty {
                        responseMessage = "No pending skill/recipe proposals."
                    } else {
                        let lines = pending.map { "• [\($0.changeType.rawValue)] \($0.targetKind.rawValue)/\($0.targetName).md — \($0.title) [ID: \($0.id)]" }
                        responseMessage = "Pending Proposals (\(pending.count)):\n" + lines.joined(separator: "\n")
                    }
                }
            } catch {
                responseMessage = "Review operation failed: \(error.localizedDescription)"
                isSuccess = false
            }
            
        case "recipes":
            RecipeEngine.shared.ensureSeeded()
            let sub = req.arguments?["subcommand"] ?? "list"
            let name = req.arguments?["name"] ?? ""
            do {
                switch sub {
                case "show":
                    if let r = RecipeEngine.shared.readRecipe(name: name) {
                        let inputsText = r.inputs.isEmpty ? "none" : r.inputs.joined(separator: ", ")
                        responseMessage = "Recipe '\(r.name)' — \(r.description)\nTriggers: \(r.triggers.joined(separator: ", "))\nInputs: \(inputsText)\n\n\(r.body)"
                    } else {
                        responseMessage = "Recipe '\(name)' not found."
                        isSuccess = false
                    }
                case "run":
                    var argsMap: [String: String] = [:]
                    if let rawJSON = req.arguments?["arguments"], let data = rawJSON.data(using: .utf8),
                       let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
                        argsMap = decoded
                    }
                    let rendered = try RecipeEngine.shared.renderRecipe(name: name, arguments: argsMap)
                    responseMessage = "Rendered recipe '\(name)':\n\n\(rendered)"
                case "delete":
                    try RecipeEngine.shared.deleteRecipe(name: name)
                    responseMessage = "Deleted recipe '\(name)'."
                default:
                    let all = RecipeEngine.shared.loadRecipes()
                    if all.isEmpty {
                        responseMessage = "No recipes installed."
                    } else {
                        let lines = all.map { "• \($0.name) — \($0.description) [inputs: \($0.inputs.isEmpty ? "none" : $0.inputs.joined(separator: ", "))]" }
                        responseMessage = "Recipes (\(all.count)):\n" + lines.joined(separator: "\n")
                    }
                }
            } catch {
                responseMessage = "Recipe operation failed: \(error.localizedDescription)"
                isSuccess = false
            }
            
        case "persona":
            let modeArg = (req.arguments?["mode"] ?? "show").lowercased()
            if modeArg == "show" || modeArg.isEmpty {
                let active = PersonaEngine.shared.activeMode
                responseMessage = "Active persona: \(active.displayName) (\(active.rawValue)) — \(active.description)"
                responseData["persona"] = active.rawValue
            } else if let mode = PersonaMode(rawValue: modeArg) {
                PersonaEngine.shared.setMode(mode)
                var cfg = PearlConfig.load()
                cfg.activePersona = mode.rawValue
                cfg.save()
                responseMessage = "Persona switched to \(mode.displayName) — \(mode.description)"
                responseData["persona"] = mode.rawValue
            } else {
                responseMessage = "Unknown persona '\(modeArg)'. Valid options: executive, ultron, jarvis"
                isSuccess = false
            }
            
        case "vault":
            let sub = req.arguments?["subcommand"] ?? "list"
            let name = req.arguments?["name"] ?? ""
            do {
                switch sub {
                case "read":
                    if let text = VaultManager.shared.readNote(name: name) {
                        responseMessage = text
                    } else {
                        responseMessage = "Vault note '\(name)' not found."
                        isSuccess = false
                    }
                case "write":
                    let content = req.arguments?["content"] ?? ""
                    try VaultManager.shared.writeNote(name: name, content: content)
                    responseMessage = "Wrote note '\(name)' to PearlVault."
                case "search":
                    let query = req.arguments?["query"] ?? name
                    let hits = VaultManager.shared.searchNotes(query: query)
                    if hits.isEmpty {
                        responseMessage = "No vault notes matched '\(query)'."
                    } else {
                        let lines = hits.prefix(15).map { "• \($0.file): \($0.snippet)" }
                        responseMessage = "Vault matches (\(hits.count)):\n" + lines.joined(separator: "\n")
                    }
                default:
                    let notes = VaultManager.shared.listNotes()
                    if notes.isEmpty {
                        responseMessage = "PearlVault is empty (\(PearlConfig.load().vaultPath))."
                    } else {
                        responseMessage = "PearlVault Notes (\(notes.count)):\n" + notes.map { "• \($0)" }.joined(separator: "\n")
                    }
                }
            } catch {
                responseMessage = "Vault operation failed: \(error.localizedDescription)"
                isSuccess = false
            }
            
        case "dream":
            do {
                let store = try? MemoryStore()
                let engine = DreamEngine(vaultManager: .shared, memoryStore: store)
                let dream = try await engine.synthesizeDream()
                responseMessage = "Dream Synthesis complete: \(dream.title)\nSaved to: \(dream.savedNotePath)\nThemes: \(dream.sharedThemes.joined(separator: ", "))\n\n\(dream.bridgeNarrative)"
            } catch {
                responseMessage = "Dream synthesis skipped: \(error.localizedDescription)"
                isSuccess = false
            }
            
        case "subbots":
            let botStr = (req.arguments?["bot_type"] ?? "search").lowercased()
            let target = req.arguments?["target"] ?? ""
            if let botType = SubBotType(rawValue: botStr), !target.isEmpty {
                let task = SubBotTask(
                    botType: botType,
                    targets: botType == .search ? [] : [target],
                    query: botType == .search ? target : nil
                )
                let results = await SubBotManager.shared.runBatch([task])
                if let first = results.first {
                    isSuccess = first.success
                    responseMessage = first.success ? first.markdownContent : (first.error ?? "SubBot failed.")
                } else {
                    isSuccess = false
                    responseMessage = "SubBot produced no output."
                }
            } else {
                isSuccess = false
                responseMessage = "Usage: subbots <search|scrape|crawl|map|monitor> <target>"
            }
            
        case "cache":
            let sub = req.arguments?["subcommand"] ?? "stats"
            if sub == "clear" {
                CacheManager.shared.clearAll()
                responseMessage = "All Pearl caches cleared."
            } else {
                responseMessage = CacheManager.shared.formattedSummary()
            }
            
        case "metrics":
            responseMessage = PerformanceMonitor.shared.formattedSummary()
            
        case "abort":
            KillSwitch.shared.trigger(reason: "Aborted via CLI IPC")
            responseMessage = "KillSwitch triggered: active agent execution halted."
            
        case "request_automation":
            // Rate-limit: each call can raise a consent dialog, so socket clients may not spam them.
            let now = Date()
            let allowed = await MainActor.run { () -> Bool in
                if let last = self.lastAutomationRequestAt, now.timeIntervalSince(last) < Self.automationRequestCooldown {
                    return false
                }
                self.lastAutomationRequestAt = now
                return true
            }
            if allowed {
                // NSAppleScript blocks until the consent dialog is answered, so run the probe off the main actor.
                let automationState = await Task.detached(priority: .userInitiated) {
                    PermissionProbe.automation(prompt: true)
                }.value
                responseData["automation"] = automationState.label
                switch automationState {
                case .granted:
                    responseMessage = "Automation (Apple Events) status: granted"
                    isSuccess = true
                case .denied:
                    responseMessage = "Automation (Apple Events) status: denied. Enable Finder and System Events in System Settings > Privacy & Security > Automation."
                    isSuccess = false
                default:
                    responseMessage = "prompt shown"
                    isSuccess = true
                }
            } else {
                responseMessage = "already requested recently"
                responseData["automation"] = "rate_limited"
                isSuccess = false
            }
            
        case "droppy_add":
            let outcome = await MainActor.run { DroppyBridge.addPaths(req.arguments?["paths"] ?? "") }
            isSuccess = outcome.success
            responseMessage = outcome.message

        default:
            responseMessage = "Unhandled command: \(cmd)"
            isSuccess = false
        }
        
        let end = mach_continuous_time()
        let latencyMs = Double(end - start) * Double(timebaseInfo.numer) / Double(timebaseInfo.denom) / 1_000_000.0
        
        return IPCResponse(
            id: req.id,
            success: isSuccess,
            message: responseMessage,
            data: responseData,
            latencyMs: latencyMs
        )
    }
    
    // MARK: - Live Runtime `tools` IPC Subcommand Handler
    
    private func handleToolsIPC(arguments: [String: String]?) -> (success: Bool, message: String, data: [String: String]) {
        let sub = (arguments?["subcommand"] ?? "list").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        
        let catalog = CentralToolCatalog.shared
        let registry = ToolRegistry.shared
        
        switch sub.isEmpty ? "list" : sub {
        case "list":
            let catalogTools = Dictionary(uniqueKeysWithValues: catalog.allTools().map { ($0.name.lowercased(), $0) })
            let registryTools = Dictionary(uniqueKeysWithValues: registry.allTools().map { ($0.name.lowercased(), $0) })
            let allKeys = Set(catalogTools.keys).union(registryTools.keys).sorted()
            
            let summaries: [ToolSummaryPayload] = allKeys.compactMap { key in
                guard let tool = catalogTools[key] ?? registryTools[key] else { return nil }
                let meta = catalog.metadata(for: key)
                let tier = meta?.tier ?? tool.tier
                let tcc = (meta?.requiredTCC ?? tool.requiredTCC).map(\.rawValue)
                let reqConfirm = meta?.requiresConfirmation ?? (tier >= .t3WorkspaceChanges)
                let supportsUndo = meta?.supportsUndo ?? tool.isReversible
                return ToolSummaryPayload(
                    name: tool.name,
                    description: meta?.description ?? tool.description,
                    tier: tier.rawValue,
                    tierLabel: "T\(tier.rawValue)",
                    isReversible: meta?.isReversible ?? tool.isReversible,
                    requiresConfirmation: reqConfirm,
                    supportsUndo: supportsUndo,
                    requiredTCC: tcc,
                    nativeAssistantExposed: meta?.nativeAssistantExposed ?? true,
                    cliExposed: meta?.cliExposed ?? true,
                    mcpExposed: meta?.mcpExposed ?? (tier <= .t2ReadPersonal),
                    registeredInCatalog: catalogTools[key] != nil,
                    registeredInRegistry: registryTools[key] != nil
                )
            }
            
            let payload = ToolsListPayload(
                catalogCount: catalogTools.count,
                registryCount: registryTools.count,
                totalCount: summaries.count,
                tools: summaries
            )
            
            var data: [String: String] = ["count": "\(summaries.count)"]
            if let encoded = try? encoder.encode(payload), let json = String(data: encoded, encoding: .utf8) {
                data["json"] = json
            }
            
            let lines = summaries.map { item in
                let tccStr = item.requiredTCC.isEmpty ? "none" : item.requiredTCC.joined(separator: ",")
                let flags = [
                    item.requiresConfirmation ? "confirm" : "auto",
                    item.isReversible ? "undo" : "no-undo",
                    item.mcpExposed ? "mcp" : "local-only"
                ].joined(separator: ", ")
                return "• [\(item.tierLabel)] \(item.name) — \(item.description) (TCC: \(tccStr); \(flags))"
            }
            let message = "Live Runtime Tools (\(summaries.count) total; catalog: \(catalogTools.count), registry: \(registryTools.count)):\n" + lines.joined(separator: "\n")
            return (true, message, data)
            
        case "inspect":
            let rawName = (arguments?["name"] ?? arguments?["tool"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawName.isEmpty else {
                return (false, "Missing 'name' argument for 'tools inspect'.", [:])
            }
            let catalogTool = catalog.tool(named: rawName)
            let registryTool = registry.tool(named: rawName)
            let meta = catalog.metadata(for: rawName)
            
            guard let liveTool = catalogTool ?? registryTool else {
                if let meta = meta {
                    let payload = ToolInspectPayload(
                        name: meta.name,
                        description: meta.description,
                        tier: meta.tier.rawValue,
                        tierLabel: "T\(meta.tier.rawValue)",
                        registeredInCatalog: false,
                        registeredInRegistry: false,
                        hasMetadata: true,
                        isReversible: meta.isReversible,
                        requiresConfirmation: meta.requiresConfirmation,
                        supportsUndo: meta.supportsUndo,
                        timeoutSeconds: meta.timeoutSeconds,
                        requiredTCC: meta.requiredTCC.map(\.rawValue),
                        nativeAssistantExposed: meta.nativeAssistantExposed,
                        cliExposed: meta.cliExposed,
                        mcpExposed: meta.mcpExposed,
                        arguments: meta.arguments
                    )
                    var data: [String: String] = [:]
                    if let encoded = try? encoder.encode(payload), let json = String(data: encoded, encoding: .utf8) {
                        data["json"] = json
                    }
                    let msg = "Tool '\(meta.name)' [T\(meta.tier.rawValue)] has catalog metadata but is NOT registered in runtime ToolRegistry."
                    return (false, msg, data)
                }
                return (false, "Tool '\(rawName)' is not registered in runtime catalog or registry.", [:])
            }
            
            let tier = meta?.tier ?? liveTool.tier
            let tcc = (meta?.requiredTCC ?? liveTool.requiredTCC).map(\.rawValue)
            let args = (meta?.arguments.isEmpty == false ? meta?.arguments : nil) ?? liveTool.argumentDescriptors
            let payload = ToolInspectPayload(
                name: liveTool.name,
                description: meta?.description ?? liveTool.description,
                tier: tier.rawValue,
                tierLabel: "T\(tier.rawValue)",
                registeredInCatalog: catalogTool != nil,
                registeredInRegistry: registryTool != nil,
                hasMetadata: meta != nil,
                isReversible: meta?.isReversible ?? liveTool.isReversible,
                requiresConfirmation: meta?.requiresConfirmation ?? (tier >= .t3WorkspaceChanges),
                supportsUndo: meta?.supportsUndo ?? liveTool.isReversible,
                timeoutSeconds: meta?.timeoutSeconds ?? 15.0,
                requiredTCC: tcc,
                nativeAssistantExposed: meta?.nativeAssistantExposed ?? true,
                cliExposed: meta?.cliExposed ?? true,
                mcpExposed: meta?.mcpExposed ?? (tier <= .t2ReadPersonal),
                arguments: args
            )
            
            var data: [String: String] = ["name": payload.name]
            if let encoded = try? encoder.encode(payload), let json = String(data: encoded, encoding: .utf8) {
                data["json"] = json
            }
            
            var lines: [String] = [
                "Tool: \(payload.name) [\(payload.tierLabel)]",
                "Description: \(payload.description)",
                "Runtime Registration: catalog=\(payload.registeredInCatalog ? "yes" : "no"), registry=\(payload.registeredInRegistry ? "yes" : "no"), metadata=\(payload.hasMetadata ? "yes" : "no")",
                "Policy: requiresConfirmation=\(payload.requiresConfirmation), reversible=\(payload.isReversible), supportsUndo=\(payload.supportsUndo), timeout=\(String(format: "%.1fs", payload.timeoutSeconds))",
                "Required TCC: \(payload.requiredTCC.isEmpty ? "none" : payload.requiredTCC.joined(separator: ", "))",
                "Exposure: assistant=\(payload.nativeAssistantExposed), cli=\(payload.cliExposed), mcp=\(payload.mcpExposed)"
            ]
            if payload.arguments.isEmpty {
                lines.append("Arguments: none")
            } else {
                lines.append("Arguments:")
                for arg in payload.arguments {
                    let reqTag = arg.isRequired ? "required" : "optional"
                    let allowed = arg.allowedValues.map { " [allowed: \($0.joined(separator: "|"))]" } ?? ""
                    lines.append("  • \(arg.name) (\(arg.type), \(reqTag)) — \(arg.description)\(allowed)")
                }
            }
            return (true, lines.joined(separator: "\n"), data)
            
        case "doctor":
            let report = catalog.auditConsistency(against: registry)
            let payload = ToolsDoctorPayload(
                isHealthy: report.isHealthy,
                catalogCount: report.catalogCount,
                registryCount: report.registryCount,
                missingFromToolRegistry: report.missingFromToolRegistry,
                missingFromCatalog: report.missingFromCatalog,
                metadataWithoutImplementation: report.metadataWithoutImplementation,
                tierMismatches: report.tierMismatches,
                descriptorMismatches: report.descriptorMismatches,
                mcpViolations: report.mcpViolations
            )
            var data: [String: String] = [
                "healthy": report.isHealthy ? "true" : "false",
                "catalogCount": "\(report.catalogCount)",
                "registryCount": "\(report.registryCount)"
            ]
            if let encoded = try? encoder.encode(payload), let json = String(data: encoded, encoding: .utf8) {
                data["json"] = json
            }
            
            var lines: [String] = [
                "Live Tool Consistency Audit: \(report.isHealthy ? "HEALTHY" : "ISSUES DETECTED")",
                "Runtime Counts: catalog=\(report.catalogCount), ToolRegistry=\(report.registryCount)"
            ]
            if !report.missingFromToolRegistry.isEmpty {
                lines.append("• Missing from ToolRegistry: \(report.missingFromToolRegistry.joined(separator: ", "))")
            }
            if !report.missingFromCatalog.isEmpty {
                lines.append("• Missing from CentralToolCatalog: \(report.missingFromCatalog.joined(separator: ", "))")
            }
            if !report.metadataWithoutImplementation.isEmpty {
                lines.append("• Metadata without runtime implementation: \(report.metadataWithoutImplementation.joined(separator: ", "))")
            }
            if !report.tierMismatches.isEmpty {
                lines.append("• Tier mismatches: \(report.tierMismatches.joined(separator: "; "))")
            }
            if !report.descriptorMismatches.isEmpty {
                lines.append("• Descriptor mismatches: \(report.descriptorMismatches.joined(separator: "; "))")
            }
            if !report.mcpViolations.isEmpty {
                lines.append("• MCP boundary violations: \(report.mcpViolations.joined(separator: "; "))")
            }
            if report.isHealthy {
                lines.append("All runtime tool registrations, schemas, tiers, and MCP boundaries verified.")
            }
            return (report.isHealthy, lines.joined(separator: "\n"), data)
            
        default:
            return (false, "Unknown tools subcommand '\(sub)'. Valid options: list, inspect, doctor", [:])
        }
    }
}
