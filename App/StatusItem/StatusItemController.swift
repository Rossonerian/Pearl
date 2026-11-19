import AppKit
import PearlCore

public extension Notification.Name {
    /// Posted when the user picks "Stop Agent Task" in the menu bar. The agent controller should stop the running task.
    static let pearlAgentStopRequested = Notification.Name("pearl.agent.stopRequested")
}

/// Menu bar item: Ask Pearl, agent stop, voice replies, mute, settings, setup guide, and quit.
public final class StatusItemController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var stopAgentItem: NSMenuItem?
    private var speakItem: NSMenuItem?
    private var muteItem: NSMenuItem?

    public var onToggleHUD: (() -> Void)?
    public var onSettingsRequested: (() -> Void)?
    public var onOnboardingRequested: (() -> Void)?
    public var onQuitRequested: (() -> Void)?

    public func setup() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusItem?.button else { return }

        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        if let image = NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: "Pearl")?.withSymbolConfiguration(config) {
            button.image = image
        } else {
            button.title = "●"
        }
        button.toolTip = "Pearl \(PearlConfig.currentVersion)"

        let menu = NSMenu()
        menu.delegate = self

        let askItem = makeItem("Ask Pearl…", symbol: "waveform.circle", action: #selector(toggleHUDClicked))
        askItem.keyEquivalent = " "
        askItem.keyEquivalentModifierMask = [.control, .option]
        menu.addItem(askItem)

        let stopItem = makeItem("Stop Agent Task", symbol: "stop.circle", action: #selector(stopAgentClicked))
        stopItem.keyEquivalent = "."
        stopItem.keyEquivalentModifierMask = [.control, .option]
        stopItem.isHidden = true
        stopAgentItem = stopItem
        menu.addItem(stopItem)

        let speak = makeItem("Speak Responses", symbol: "speaker.wave.2", action: #selector(toggleSpeakClicked))
        speakItem = speak
        menu.addItem(speak)

        let mute = makeItem("Mute for 1 Hour", symbol: "speaker.slash", action: #selector(toggleMuteClicked))
        muteItem = mute
        menu.addItem(mute)

        menu.addItem(NSMenuItem.separator())

        let settingsItem = makeItem("Settings…", symbol: "gearshape", action: #selector(settingsClicked))
        settingsItem.keyEquivalent = ","
        menu.addItem(settingsItem)

        menu.addItem(makeItem("Setup Guide…", symbol: "checklist", action: #selector(onboardingClicked)))

        menu.addItem(NSMenuItem.separator())

        let quitItem = makeItem("Quit Pearl", symbol: "power", action: #selector(quitClicked))
        quitItem.keyEquivalent = "q"
        menu.addItem(quitItem)

        statusItem?.menu = menu
    }

    private func makeItem(_ title: String, symbol: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        item.target = self
        return item
    }

    public func menuWillOpen(_ menu: NSMenu) {
        // The menu is always opened on the main thread, so the main-actor agent state is safe to read here.
        let agentRunning = MainActor.assumeIsolated { AgentController.shared?.isRunning ?? false }
        stopAgentItem?.isHidden = !agentRunning

        speakItem?.state = VoicePreferences.speakResponsesPreference ? .on : .off

        if let until = VoicePreferences.muteUntil, VoicePreferences.isMuted {
            muteItem?.title = "Unmute (muted until \(until.formatted(date: .omitted, time: .shortened)))"
            muteItem?.image = NSImage(systemSymbolName: "speaker.wave.2", accessibilityDescription: nil)
        } else {
            muteItem?.title = "Mute for 1 Hour"
            muteItem?.image = NSImage(systemSymbolName: "speaker.slash", accessibilityDescription: nil)
        }
    }

    @objc private func toggleHUDClicked() {
        onToggleHUD?()
    }

    @objc private func stopAgentClicked() {
        NotificationCenter.default.post(name: .pearlAgentStopRequested, object: nil)
    }

    @objc private func toggleSpeakClicked() {
        VoicePreferences.speakResponsesPreference.toggle()
    }

    @objc private func toggleMuteClicked() {
        if VoicePreferences.isMuted {
            VoicePreferences.unmute()
        } else {
            VoicePreferences.mute(for: 60 * 60)
        }
    }

    @objc private func settingsClicked() {
        onSettingsRequested?()
    }

    @objc private func onboardingClicked() {
        onOnboardingRequested?()
    }

    @objc private func quitClicked() {
        onQuitRequested?()
    }
}
