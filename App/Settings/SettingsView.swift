import SwiftUI
import AppKit
import UniformTypeIdentifiers
import Observation
import EventKit
import AVFoundation
import Speech
import CoreGraphics
import CoreServices
import ApplicationServices
import ServiceManagement
import PearlCore
import PearlTools
import PearlMemory
import PearlVoice

public enum TCCPermissionState: Sendable, Equatable {
    case granted
    case writeOnly
    case notDetermined
    case denied
    case restricted

    public var label: String {
        switch self {
        case .granted: return "Granted"
        case .writeOnly: return "Write-Only"
        case .notDetermined: return "Not Requested"
        case .denied: return "Denied"
        case .restricted: return "Restricted"
        }
    }

    public var symbolName: String {
        switch self {
        case .granted: return "checkmark.circle.fill"
        case .writeOnly, .notDetermined: return "exclamationmark.triangle.fill"
        case .denied, .restricted: return "xmark.circle.fill"
        }
    }

    public var tintColor: Color {
        switch self {
        case .granted: return .green
        case .writeOnly, .notDetermined: return .orange
        case .denied, .restricted: return .red
        }
    }
}

public struct TCCPermissionEntry: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let description: String
    public let state: TCCPermissionState
    public let settingsURL: String
}

/// The five panes of Settings, in display order.
public enum SettingsPane: String, CaseIterable, Identifiable, Sendable {
    case general
    case appearance
    case voice
    case agent
    case privacyAndModels

    public var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .appearance: return "Appearance"
        case .voice: return "Voice"
        case .agent: return "Agent"
        case .privacyAndModels: return "Privacy & Models"
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .appearance: return "paintpalette"
        case .voice: return "waveform"
        case .agent: return "wand.and.stars"
        case .privacyAndModels: return "lock.shield"
        }
    }
}

@Observable
public final class SettingsViewModel {
    public var selectedPane: SettingsPane = .general
    public var deterministicTierEnabled = true
    public var localLLMTierEnabled = true
    public var cloudTierEnabled = true
    public var fastModelID = "claude-haiku-5-5"
    public var escalationModelID = "claude-sonnet-5-5"
    public var modelEndpoint = "https://api.anthropic.com/v1/messages"
    public var monthlySpendCap: Double = 10.0
    /// 0 means no daily cap.
    public var dailySpendCap: Double = 0.0
    public var maxTokensPerTurn: Int = 4096
    public var currentSpendMonth: Double = 0.0
    public var currentSpendToday: Double = 0.0
    /// Caps at or above `SpendCapTracker.warningFraction`, e.g. "Daily cap at 85%".
    public var capWarnings: [String] = []
    public var factCount: Int = 0
    public var profileByteCount: Int = 0
    public var schemaVersion: Int = 1
    public var storedFacts: [MemoryFact] = []
    public var showFacts = false
    public var showWipeAlert = false
    public var showHistoryAlert = false
    public var showResetAlert = false
    public var statusMessage = ""
    public var launchAtLoginEnabled = false
    public var speakResponsesPreference = true
    public var followUpWindowEnabled = true
    public var hasAnthropicKey = false
    public var anthropicKeyInput = ""
    public var keyStatusMessage = ""
    public var hasFirecrawlKey = false
    public var firecrawlKeyInput = ""
    public var firecrawlKeyStatusMessage = ""
    public var loginItemNotice = ""
    public var loginItemRequiresApproval = false
    public var activePersona = "executive"
    public let auditLogPath = PearlStoragePaths.fileURL(named: "audit.log").path

    // Folders & TCC Permissions
    public var folderEntries: [ApprovedFolderEntry] = []
    public var folderStatusMessage = ""
    public var folderErrorMessage: String? = nil
    public var tccEntries: [TCCPermissionEntry] = []

    public init() {}

    /// Two-way binding to a stored property, for controls that need no side effects.
    func binding<T>(_ keyPath: ReferenceWritableKeyPath<SettingsViewModel, T>) -> Binding<T> {
        Binding(get: { self[keyPath: keyPath] }, set: { self[keyPath: keyPath] = $0 })
    }
}

/// Native SwiftUI Settings window for Pearl.
/// Five panes: General, Appearance, Voice, Agent, and Privacy & Models.
public struct SettingsView: View {
    public var state = SettingsViewModel()
    @ObservedObject private var appearance = PearlAppearance.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init() {}

    public var body: some View {
        TabView(selection: Binding(get: { state.selectedPane }, set: { state.selectedPane = $0 })) {
            generalPane
                .tabItem { Label(SettingsPane.general.title, systemImage: SettingsPane.general.systemImage) }
                .tag(SettingsPane.general)

            appearancePane
                .tabItem { Label(SettingsPane.appearance.title, systemImage: SettingsPane.appearance.systemImage) }
                .tag(SettingsPane.appearance)

            VoiceSettingsView()
                .tabItem { Label(SettingsPane.voice.title, systemImage: SettingsPane.voice.systemImage) }
                .tag(SettingsPane.voice)

            AgentSettingsView()
                .tabItem { Label(SettingsPane.agent.title, systemImage: SettingsPane.agent.systemImage) }
                .tag(SettingsPane.agent)

            privacyAndModelsPane
                .tabItem { Label(SettingsPane.privacyAndModels.title, systemImage: SettingsPane.privacyAndModels.systemImage) }
                .tag(SettingsPane.privacyAndModels)
        }
        .frame(minWidth: 640, idealWidth: 680, maxWidth: .infinity, minHeight: 560, idealHeight: 640, maxHeight: .infinity)
        .tint(Color(nsColor: appearance.accentColor))
        .dynamicTypeSize(appearance.textScale.dynamicTypeSize)
        .alert("Wipe All Memory?", isPresented: state.binding(\.showWipeAlert)) {
            Button("Cancel", role: .cancel) {}
            Button("Erase All Facts", role: .destructive) { wipeMemory() }
        } message: {
            Text("This permanently deletes all stored profile facts and learned user context. This cannot be undone.")
        }
        .alert("Clear Conversation History?", isPresented: state.binding(\.showHistoryAlert)) {
            Button("Cancel", role: .cancel) {}
            Button("Clear History", role: .destructive) { clearHistory() }
        } message: {
            Text("This clears the current conversation context. Saved memories and the audit log are not affected.")
        }
        .alert("Reset Appearance to Defaults?", isPresented: state.binding(\.showResetAlert)) {
            Button("Cancel", role: .cancel) {}
            Button("Reset", role: .destructive) {
                appearance.reset()
                state.statusMessage = "Appearance reset to defaults."
            }
        } message: {
            Text("Accent, glass, HUD size, position, text size, motion, and voice visual style return to their defaults.")
        }
        .onAppear {
            loadConfig()
            loadMemoryStats()
            refreshFoldersAndPermissions()
        }
    }

    // MARK: - Pane 1: General

    private var generalPane: some View {
        Form {
            Section(header: Label("Startup & Hotkey", systemImage: "keyboard")) {
                Toggle("Launch Pearl at login", isOn: Binding(
                    get: { state.launchAtLoginEnabled },
                    set: { applyLaunchAtLoginToggle($0) }
                ))
                Text("Starts Pearl as a background menu bar app when you sign in to macOS.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if !state.loginItemNotice.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: state.loginItemRequiresApproval ? "exclamationmark.triangle.fill" : "info.circle")
                            .foregroundStyle(state.loginItemRequiresApproval ? .orange : .secondary)
                            .accessibilityHidden(true)
                        Text(state.loginItemNotice)
                            .font(.caption)
                            .foregroundStyle(state.loginItemRequiresApproval ? .orange : .secondary)
                        if state.loginItemRequiresApproval {
                            Spacer()
                            Button("Open Login Items…") {
                                openSystemSettingsPane("x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }

                LabeledContent("Global Hotkey") {
                    Text("⌃⌥Space (Control + Option + Space)")
                        .font(.system(.body, design: .monospaced))
                }
                Text("Opens Pearl's HUD from any app, including full-screen apps.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(header: Label("Assistant", systemImage: "person.wave.2")) {
                Picker("Persona", selection: Binding(
                    get: { state.activePersona },
                    set: { newValue in
                        state.activePersona = newValue
                        if let mode = PersonaMode(rawValue: newValue) {
                            PersonaEngine.shared.setMode(mode)
                        }
                        saveConfig()
                    }
                )) {
                    ForEach(PersonaMode.allCases, id: \.rawValue) { mode in
                        Text("\(mode.displayName) — \(mode.description)").tag(mode.rawValue)
                    }
                }

                Toggle("Speak responses", isOn: Binding(
                    get: { state.speakResponsesPreference },
                    set: { newValue in
                        state.speakResponsesPreference = newValue
                        VoicePreferences.speakResponsesPreference = newValue
                    }
                ))
                Text("Answers to voice questions are read aloud. Mute for 1 Hour in the menu bar pauses speech temporarily.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Keep listening briefly after an answer", isOn: Binding(
                    get: { state.followUpWindowEnabled },
                    set: { newValue in
                        state.followUpWindowEnabled = newValue
                        VoicePreferences.followUpWindowEnabled = newValue
                    }
                ))
                Text("Lets you ask a follow-up without pressing the hotkey again.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(header: Label("Updates", systemImage: "arrow.triangle.2.circlepath")) {
                Text("Install new versions with Homebrew: brew upgrade --cask pearl")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            Section(header: Label("About This Mac", systemImage: "info.circle")) {
                LabeledContent("Version") {
                    Text("Pearl \(PearlConfig.currentVersion)")
                        .font(.system(.body, design: .monospaced))
                }
                LabeledContent("Processor") {
                    Text(MacHardware.chipName)
                }
                LabeledContent("Memory") {
                    Text(MacHardware.memoryDescription)
                        .font(.system(.body, design: .monospaced))
                }
                LabeledContent("Service Connection") {
                    Text("Local Unix domain socket")
                        .font(.system(.body, design: .monospaced))
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Pane 2: Appearance

    private var appearancePane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if reduceTransparency || reduceMotion {
                    accessibilityOverrideNotice
                }

                appearanceCard("Accent Color", systemImage: "paintpalette") {
                    HStack(spacing: 10) {
                        ForEach(AccentPreset.allCases) { preset in
                            accentSwatch(preset)
                        }
                        Spacer()
                        Text(appearance.accent.displayName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                appearanceCard("Glass", systemImage: "square.stack.3d.up") {
                    Picker("Glass style", selection: $appearance.glassStyle) {
                        ForEach(GlassStyle.allCases) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    HStack(spacing: 10) {
                        Text("Tint strength")
                            .foregroundStyle(appearance.glassStyle == .tinted ? .primary : .secondary)
                        Slider(value: $appearance.tintStrength, in: PearlAppearance.tintStrengthRange)
                            .disabled(appearance.glassStyle != .tinted)
                            .accessibilityLabel("Tint strength")
                            .accessibilityValue("\(Int((appearance.tintStrength * 100).rounded())) percent")
                        Text("\(Int((appearance.tintStrength * 100).rounded()))%")
                            .font(.system(.caption, design: .monospaced).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                            .accessibilityHidden(true)
                    }
                    Text(appearance.glassStyle == .tinted
                         ? "Glass is tinted toward the accent color."
                         : "Tint strength applies only when Glass style is Tinted.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                appearanceCard("Voice Visual", systemImage: "waveform") {
                    Picker("Voice visual", selection: $appearance.voiceVisualStyle) {
                        ForEach(VoiceVisualStyle.allCases) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Text("Shown while Pearl listens, thinks, and speaks.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                appearanceCard("HUD", systemImage: "capsule") {
                    settingRow("Size") {
                        Picker("HUD size", selection: $appearance.hudSize) {
                            ForEach(HUDSize.allCases) { size in
                                Text(size.displayName).tag(size)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 240)
                    }
                    settingRow("Position") {
                        Picker("HUD position", selection: $appearance.hudPosition) {
                            ForEach(HUDPosition.allCases) { position in
                                Text(position.displayName).tag(position)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 240)
                    }
                    Toggle("Show history as cards", isOn: $appearance.showHistoryCards)

                    HStack {
                        Button("Preview HUD") {
                            NotificationCenter.default.post(name: .pearlPreviewHUD, object: nil)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityHint("Shows the HUD briefly at the selected position")
                        Spacer()
                    }
                }

                appearanceCard("Motion", systemImage: "wind") {
                    settingRow("Animation speed") {
                        Picker("Animation speed", selection: $appearance.animationSpeed) {
                            ForEach(AnimationSpeed.allCases) { speed in
                                Text(speed.displayName).tag(speed)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 240)
                    }
                }

                appearanceCard("Text Size", systemImage: "textformat.size") {
                    Picker("Text size", selection: $appearance.textScale) {
                        ForEach(TextScale.allCases) { scale in
                            Text(scale.displayName).tag(scale)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Text("Scales text in the HUD, Settings, and Onboarding.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Spacer()
                    Button("Reset to Defaults…") {
                        state.showResetAlert = true
                    }
                    .buttonStyle(.bordered)
                    .accessibilityHint("Asks for confirmation before resetting appearance settings")
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Shown when macOS accessibility settings override the appearance choices.
    private var accessibilityOverrideNotice: some View {
        VStack(alignment: .leading, spacing: 4) {
            if reduceTransparency {
                Label("Reduce Transparency is on: glass is drawn opaque, so Glass style and tint have no visible effect.", systemImage: "info.circle")
            }
            if reduceMotion {
                Label("Reduce Motion is on: HUD animations are disabled, so Animation speed has no effect.", systemImage: "info.circle")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
    }

    /// A top-level glass card. Controls inside use plain styles so glass is never nested.
    @ViewBuilder
    private func appearanceCard<Content: View>(
        _ title: String,
        systemImage: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: systemImage)
                .font(.headline)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 14))
    }

    @ViewBuilder
    private func settingRow<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack {
            Text(title)
            Spacer()
            control()
        }
    }

    private func accentSwatch(_ preset: AccentPreset) -> some View {
        let isSelected = appearance.accent == preset
        return Button {
            appearance.accent = preset
        } label: {
            ZStack {
                if isSelected {
                    Circle()
                        .strokeBorder(Color.primary.opacity(0.85), lineWidth: 2)
                        .frame(width: 30, height: 30)
                }
                Circle()
                    .fill(Color(nsColor: preset.color))
                    .frame(width: 22, height: 22)
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
            }
            .frame(width: 30, height: 30)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(preset.displayName)
        .accessibilityLabel("\(preset.displayName) accent")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - Pane 5: Privacy & Models

    private var privacyAndModelsPane: some View {
        Form {
            Section(header: Label("Execution Tiers", systemImage: "bolt.shield")) {
                Toggle("Tier 1: Deterministic actions (under 1 ms)", isOn: Binding(
                    get: { state.deterministicTierEnabled },
                    set: { state.deterministicTierEnabled = $0; saveConfig() }
                ))
                Text("Direct native actions for audio, power, and windows. No token cost.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Tier 2: Local models (under 50 ms)", isOn: Binding(
                    get: { state.localLLMTierEnabled },
                    set: { newValue in
                        state.localLLMTierEnabled = newValue
                        saveConfig()
                    }
                ))
                Text("Private on-device inference with Apple Foundation Models or quantized MLX open-weights.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Tier 3: Cloud frontier escalation", isOn: Binding(
                    get: { state.cloudTierEnabled },
                    set: { state.cloudTierEnabled = $0; saveConfig() }
                ))
                Text("Sends complex multi-step requests to the model endpoint below. Off keeps everything on this Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(header: Label("Model Configuration", systemImage: "slider.horizontal.3")) {
                TextField("Fast model", text: state.binding(\.fastModelID))
                    .font(.system(.body, design: .monospaced))
                    .accessibilityLabel("Fast model identifier")
                TextField("Escalation model", text: state.binding(\.escalationModelID))
                    .font(.system(.body, design: .monospaced))
                    .accessibilityLabel("Escalation model identifier")
                TextField("Provider endpoint", text: state.binding(\.modelEndpoint))
                    .font(.system(.body, design: .monospaced))
                    .accessibilityLabel("Provider endpoint URL")

                HStack {
                    Spacer()
                    Button("Save Model Configuration") {
                        saveConfig()
                        state.statusMessage = "Model settings updated."
                    }
                    .buttonStyle(.glassProminent)
                }
            }

            Section(header: Label("Spend & Turn Limits", systemImage: "creditcard")) {
                HStack {
                    Text("Monthly spend cap")
                    Spacer()
                    Text(String(format: "$%.2f USD", state.monthlySpendCap))
                        .font(.system(.body, design: .monospaced).monospacedDigit())
                        .fontWeight(.semibold)
                }
                Slider(
                    value: Binding(
                        get: { state.monthlySpendCap },
                        set: { newValue in
                            state.monthlySpendCap = newValue
                            saveConfig()
                        }
                    ),
                    in: 1.0...50.0,
                    step: 1.0
                )
                .accessibilityLabel("Monthly spend cap")
                .accessibilityValue(String(format: "%.0f dollars", state.monthlySpendCap))
                Text("When cloud spend this month reaches the cap, Pearl stays on local Tier 1–2 engines.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack {
                    Text("Daily spend cap")
                    Spacer()
                    Text(state.dailySpendCap > 0 ? String(format: "$%.2f USD", state.dailySpendCap) : "Off")
                        .font(.system(.body, design: .monospaced).monospacedDigit())
                        .fontWeight(.semibold)
                }
                Slider(
                    value: Binding(
                        get: { state.dailySpendCap },
                        set: { newValue in
                            state.dailySpendCap = newValue
                            saveConfig()
                        }
                    ),
                    in: 0.0...20.0,
                    step: 1.0
                )
                .accessibilityLabel("Daily spend cap")
                .accessibilityValue(state.dailySpendCap > 0 ? String(format: "%.0f dollars", state.dailySpendCap) : "Off")
                Text("Optional. When today's cloud spend reaches it, Pearl stays local until midnight.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Stepper(
                    "Max tokens per turn: \(state.maxTokensPerTurn)",
                    value: Binding(
                        get: { state.maxTokensPerTurn },
                        set: { newValue in
                            state.maxTokensPerTurn = newValue
                            saveConfig()
                        }
                    ),
                    in: 512...8192,
                    step: 512
                )
                .font(.system(.body).monospacedDigit())

                HStack {
                    Text("Estimated spend this month")
                    Spacer()
                    Text(String(format: "$%.4f / $%.2f", state.currentSpendMonth, state.monthlySpendCap))
                        .font(.system(.body, design: .monospaced).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: min(state.currentSpendMonth, state.monthlySpendCap), total: max(1.0, state.monthlySpendCap))
                    .accessibilityLabel("Estimated spend this month")
                if state.dailySpendCap > 0 {
                    HStack {
                        Text("Estimated spend today")
                        Spacer()
                        Text(String(format: "$%.4f / $%.2f", state.currentSpendToday, state.dailySpendCap))
                            .font(.system(.body, design: .monospaced).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(state.capWarnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            apiKeySection(
                title: "Anthropic API Key",
                systemImage: "key",
                hasKey: state.hasAnthropicKey,
                input: state.binding(\.anthropicKeyInput),
                message: state.keyStatusMessage,
                onSave: saveAnthropicKey,
                onRemove: removeAnthropicKey
            )

            apiKeySection(
                title: "Firecrawl API Key",
                systemImage: "flame",
                hasKey: state.hasFirecrawlKey,
                input: state.binding(\.firecrawlKeyInput),
                message: state.firecrawlKeyStatusMessage,
                onSave: saveFirecrawlKey,
                onRemove: removeFirecrawlKey
            )

            Section(header: Label("Approved Folders", systemImage: "folder.badge.gearshape")) {
                if state.folderEntries.isEmpty {
                    Text("No approved folders configured.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(state.folderEntries, id: \.id) { entry in
                        folderEntryRow(entry)
                    }
                }

                HStack(spacing: 10) {
                    Button("Authorize Folder…") {
                        authorizeFolder()
                    }
                    .buttonStyle(.glassProminent)
                    .accessibilityLabel("Authorize folder")

                    Button("Revalidate") {
                        revalidateFolders()
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Revalidate approved folder permissions")

                    Spacer()
                }

                if let errorMsg = state.folderErrorMessage, !errorMsg.isEmpty {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.octagon.fill")
                            .foregroundStyle(.red)
                            .accessibilityHidden(true)
                        Text(errorMsg)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    .accessibilityElement(children: .combine)
                } else if !state.folderStatusMessage.isEmpty {
                    Text(state.folderStatusMessage)
                        .font(.caption)
                        .foregroundStyle(.green)
                }

                Text("Filesystem tools are limited to approved folders. System paths, ~/.ssh, Keychains, and .env files stay blocked.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(header: Label("macOS Permissions", systemImage: "checkmark.shield")) {
                ForEach(state.tccEntries) { entry in
                    tccPermissionRow(entry)
                }

                HStack(spacing: 10) {
                    Button("Refresh Status") {
                        refreshTCCPermissions()
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    Button("Open Privacy & Security…") {
                        openSystemSettingsPane("x-apple.systempreferences:com.apple.preference.security?Privacy")
                    }
                    .buttonStyle(.bordered)
                }
            }

            Section(header: Label("Memory", systemImage: "externaldrive.badge.checkmark")) {
                LabeledContent("Stored facts") {
                    Text("\(state.factCount)")
                        .font(.system(.body, design: .monospaced).monospacedDigit())
                }
                LabeledContent("Profile size") {
                    Text("\(state.profileByteCount) bytes (schema v\(state.schemaVersion))")
                        .font(.system(.body, design: .monospaced).monospacedDigit())
                }

                DisclosureGroup(isExpanded: Binding(
                    get: { state.showFacts },
                    set: { newValue in
                        state.showFacts = newValue
                        if newValue { loadFacts() }
                    }
                )) {
                    if state.storedFacts.isEmpty {
                        Text("No stored facts.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(state.storedFacts) { fact in
                            HStack(alignment: .top, spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(fact.content)
                                        .font(.subheadline)
                                        .textSelection(.enabled)
                                    Text("\(fact.source) · \(fact.date)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(role: .destructive) {
                                    forgetFact(fact)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .help("Forget this fact")
                                .accessibilityLabel("Forget fact: \(fact.content)")
                            }
                        }
                    }
                } label: {
                    Text("View stored facts")
                }

                HStack(spacing: 12) {
                    Button("Export Memory (JSON)…") {
                        exportMemoryJSON()
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    Button("Forget All Memory…", role: .destructive) {
                        state.showWipeAlert = true
                    }
                    .buttonStyle(.bordered)
                }

                if !state.statusMessage.isEmpty {
                    Text(state.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Text("Memory is stored on this Mac in readable Markdown with SQLite search. It is never synced to the cloud.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(header: Label("History & Audit Log", systemImage: "list.bullet.rectangle")) {
                HStack {
                    Button("Clear Conversation History…", role: .destructive) {
                        state.showHistoryAlert = true
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                }

                LabeledContent("Audit log") {
                    Text(state.auditLogPath)
                        .font(.system(.caption, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                HStack {
                    Button("Reveal Audit Log in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: state.auditLogPath)])
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Spacer()
                }
                Text("Every tool action is recorded in a tamper-evident hash chain.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(header: Label("Privacy", systemImage: "hand.raised.shield.fill")) {
                Label("Everything runs on this Mac", systemImage: "macbook")
                    .fontWeight(.medium)
                Text("Pearl has no analytics or tracking. Network requests go only to the model endpoint you set, and only when Tier 3 is on and under your spend cap.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    /// One API key entry: status, a secure field, and save/remove actions.
    private func apiKeySection(
        title: String,
        systemImage: String,
        hasKey: Bool,
        input: Binding<String>,
        message: String,
        onSave: @escaping () -> Void,
        onRemove: @escaping () -> Void
    ) -> some View {
        Section(header: Label(title, systemImage: systemImage)) {
            LabeledContent("Status") {
                Text(hasKey ? "Key set (stored in Keychain)" : "No key set")
                    .foregroundStyle(hasKey ? .green : .secondary)
            }
            SecureField("Paste API key", text: input)
                .font(.system(.body, design: .monospaced))
                .accessibilityLabel(title)
            HStack(spacing: 10) {
                Button("Save Key") { onSave() }
                    .buttonStyle(.bordered)
                    .disabled(input.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button("Remove Key", role: .destructive) { onRemove() }
                    .buttonStyle(.bordered)
                    .disabled(!hasKey)

                Spacer()
            }
            if !message.isEmpty {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Subviews: Folder & TCC Rows

    @ViewBuilder
    private func folderEntryRow(_ entry: ApprovedFolderEntry) -> some View {
        HStack(spacing: 10) {
            folderStatusIcon(for: entry.status)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.displayPath)
                        .font(.subheadline)
                        .fontWeight(.medium)

                    if entry.hasSecurityScopedBookmark {
                        Label("Bookmark", systemImage: "bookmark.fill")
                            .font(.caption2)
                            .foregroundStyle(Color(nsColor: PearlAppearance.shared.accentColor))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color(nsColor: PearlAppearance.shared.accentColor).opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }

                    if entry.isDefault {
                        Text("Default")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                }

                Text(entry.canonicalPath)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            if entry.status == .needsAuthorization || entry.status == .bookmarkStale {
                Button("Authorize…") {
                    authorizeFolder(suggestedURL: URL(fileURLWithPath: entry.canonicalPath))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel("Authorize \(entry.displayPath)")
            }

            if !entry.isDefault {
                Button(role: .destructive) {
                    removeFolder(entry)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Remove \(entry.displayPath)")
                .accessibilityLabel("Remove \(entry.displayPath)")
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func folderStatusIcon(for status: FolderAccessStatus) -> some View {
        switch status {
        case .accessible:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .accessibilityLabel("Accessible")
        case .needsAuthorization:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityLabel("Needs authorization")
        case .bookmarkStale:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityLabel("Bookmark stale")
        case .missing:
            Image(systemName: "questionmark.circle")
                .foregroundStyle(.secondary)
                .accessibilityLabel("Folder missing")
        }
    }

    @ViewBuilder
    private func tccPermissionRow(_ entry: TCCPermissionEntry) -> some View {
        HStack(spacing: 10) {
            Image(systemName: entry.state.symbolName)
                .foregroundStyle(entry.state.tintColor)
                .accessibilityLabel(entry.state.label)

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .font(.subheadline)
                    .fontWeight(.medium)
                Text(entry.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Text(entry.state.label)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(entry.state.tintColor)

            if entry.state != .granted {
                Button(entry.id == "automation" ? "Request…" : "Open Settings…") {
                    if entry.id == "automation" {
                        requestAutomationPermission()
                    }
                    openSystemSettingsPane(entry.settingsURL)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel("Open System Settings for \(entry.name)")
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - Helpers

    private func loadConfig() {
        let config = PearlConfig.load()
        state.fastModelID = config.fastModelID
        state.escalationModelID = config.escalationModelID
        state.modelEndpoint = config.modelProviderEndpoint
        state.monthlySpendCap = config.monthlySpendCapUSD
        state.dailySpendCap = config.dailySpendCapUSD
        state.maxTokensPerTurn = config.maxTokensPerTurn
        state.activePersona = PersonaEngine.shared.activeMode.rawValue
        state.launchAtLoginEnabled = config.launchAtLoginEnabled
        state.localLLMTierEnabled = config.mlxEnabled || config.pccEnabled
        state.speakResponsesPreference = VoicePreferences.speakResponsesPreference
        state.followUpWindowEnabled = VoicePreferences.followUpWindowEnabled
        state.currentSpendMonth = SpendCapTracker.shared.currentSpend()
        refreshSpendStatus()
        refreshAnthropicKeyStatus()
        refreshFirecrawlKeyStatus()

        if Bundle.main.bundleURL.pathExtension == "app" {
            let status = AppDelegate.currentLaunchAtLoginStatus
            state.loginItemRequiresApproval = (status == .requiresApproval)
            if status == .requiresApproval {
                state.loginItemNotice = "Approval required in System Settings → General → Login Items."
            }
        }
    }

    private func saveConfig() {
        var config = PearlConfig.load()
        config.fastModelID = state.fastModelID
        config.escalationModelID = state.escalationModelID
        config.modelProviderEndpoint = state.modelEndpoint
        config.monthlySpendCapUSD = state.monthlySpendCap
        config.dailySpendCapUSD = state.dailySpendCap
        config.maxTokensPerTurn = state.maxTokensPerTurn
        config.activePersona = state.activePersona
        config.launchAtLoginEnabled = state.launchAtLoginEnabled
        config.mlxEnabled = state.localLLMTierEnabled
        config.save()

        SpendCapTracker.shared.apply(config)
        refreshSpendStatus()
    }

    private func refreshSpendStatus() {
        let tracker = SpendCapTracker.shared
        state.currentSpendToday = tracker.currentDailySpend()
        state.capWarnings = tracker.capsNearingLimit().map { usage in
            let name = usage.period == .day ? "Daily" : "Monthly"
            return "\(name) cap at \(Int((usage.fraction * 100).rounded(.down)))%"
        }
    }

    private func applyLaunchAtLoginToggle(_ enabled: Bool) {
        state.launchAtLoginEnabled = enabled
        saveConfig()

        let result = AppDelegate.setLaunchAtLogin(enabled)
        switch result {
        case .success(let status):
            state.loginItemRequiresApproval = (status == .requiresApproval)
            if status == .requiresApproval {
                state.loginItemNotice = "Approval required in System Settings → General → Login Items."
            } else {
                state.loginItemNotice = enabled ? "Pearl registered to launch at login." : ""
            }
        case .failure(let error):
            state.loginItemRequiresApproval = false
            state.loginItemNotice = "Preference saved. Login item registration requires the bundled Pearl.app (\(error.localizedDescription))."
        }
    }

    @MainActor
    private func authorizeFolder(suggestedURL: URL? = nil) {
        guard let selectedURL = FilesystemPermissionManager.shared.promptUserToAuthorizeFolder(suggestedURL: suggestedURL) else {
            return
        }
        let entries = FilesystemPermissionManager.shared.approvedFolderEntries()
        state.folderEntries = entries
        state.folderErrorMessage = nil
        let matched = entries.first(where: { $0.canonicalPath == selectedURL.resolvingSymlinksInPath().path })
        state.folderStatusMessage = "Authorized \(matched?.displayPath ?? selectedURL.lastPathComponent)"
    }

    @MainActor
    private func revalidateFolders() {
        let entries = FilesystemPermissionManager.shared.revalidateBookmarks()
        state.folderEntries = entries
        state.folderErrorMessage = nil
        let accessibleCount = entries.filter { $0.status == .accessible }.count
        state.folderStatusMessage = "Revalidated \(accessibleCount)/\(entries.count) approved folder(s)."
    }

    @MainActor
    private func removeFolder(_ entry: ApprovedFolderEntry) {
        FilesystemPermissionManager.shared.removeApprovedFolder(path: entry.canonicalPath)
        var updated = FilesystemPermissionManager.shared.approvedFolderEntries()
        if updated.contains(where: { $0.id == entry.id }) {
            FilesystemPermissionManager.shared.removeApprovedFolder(path: entry.displayPath)
            updated = FilesystemPermissionManager.shared.approvedFolderEntries()
        }
        state.folderEntries = updated
        state.folderErrorMessage = nil
        state.folderStatusMessage = "Removed \(entry.displayPath)"
    }

    @MainActor
    private func refreshFoldersAndPermissions() {
        state.folderEntries = FilesystemPermissionManager.shared.approvedFolderEntries()
        refreshTCCPermissions()
    }

    @MainActor
    private func refreshTCCPermissions() {
        state.tccEntries = [
            TCCPermissionEntry(
                id: "reminders",
                name: "Reminders",
                description: "Create, read, and complete Apple Reminders.",
                state: PermissionProbe.reminders(),
                settingsURL: PermissionProbe.Pane.reminders
            ),
            TCCPermissionEntry(
                id: "calendar",
                name: "Calendar",
                description: "Inspect availability and schedule calendar events.",
                state: PermissionProbe.calendars(),
                settingsURL: PermissionProbe.Pane.calendars
            ),
            TCCPermissionEntry(
                id: "screen_recording",
                name: "Screen Recording",
                description: "Screen text reading and screenshot capture.",
                state: PermissionProbe.screenRecording(),
                settingsURL: PermissionProbe.Pane.screenRecording
            ),
            TCCPermissionEntry(
                id: "accessibility",
                name: "Accessibility",
                description: "Lets Pearl operate apps for you during agent tasks.",
                state: PermissionProbe.accessibility(),
                settingsURL: PermissionProbe.Pane.accessibility
            ),
            TCCPermissionEntry(
                id: "microphone",
                name: "Microphone",
                description: "Push-to-talk audio capture.",
                state: PermissionProbe.microphone(),
                settingsURL: PermissionProbe.Pane.microphone
            ),
            TCCPermissionEntry(
                id: "speech_recognition",
                name: "Speech Recognition",
                description: "On-device voice command transcription.",
                state: PermissionProbe.speechRecognition(),
                settingsURL: PermissionProbe.Pane.speechRecognition
            ),
            TCCPermissionEntry(
                id: "automation",
                name: "Automation (Apple Events)",
                description: "Control Finder and System Events for workflow automation.",
                state: PermissionProbe.automation(prompt: false),
                settingsURL: PermissionProbe.Pane.automation
            )
        ]
    }

    @MainActor
    private func requestAutomationPermission() {
        _ = PermissionProbe.automation(prompt: true)
        refreshTCCPermissions()
    }

    // MARK: - Anthropic API Key (Keychain account "anthropic", service "ai.pearl.keys")

    /// Accounts FrontierProvider reads, in order. Removing a key clears all of them.
    private static let anthropicKeyAccounts = ["anthropic", "anthropic_api_key", "frontier_api_key"]

    private func refreshAnthropicKeyStatus() {
        let stored = try? KeychainService.shared.loadKey(account: "anthropic")
        state.hasAnthropicKey = !(stored ?? "").isEmpty
    }

    private func saveAnthropicKey() {
        let trimmed = state.anthropicKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try KeychainService.shared.saveKey(trimmed, account: "anthropic")
            state.anthropicKeyInput = ""
            state.keyStatusMessage = "Anthropic key saved to Keychain."
        } catch {
            state.keyStatusMessage = "Could not save key: \(error.localizedDescription)"
        }
        refreshAnthropicKeyStatus()
    }

    private func removeAnthropicKey() {
        for account in Self.anthropicKeyAccounts {
            try? KeychainService.shared.deleteKey(account: account)
        }
        state.anthropicKeyInput = ""
        state.keyStatusMessage = "Anthropic key removed."
        refreshAnthropicKeyStatus()
    }

    // MARK: - Firecrawl API Key (Keychain account "firecrawl", service "ai.pearl.keys")

    private func refreshFirecrawlKeyStatus() {
        let stored = try? KeychainService.shared.loadKey(account: PearlConfig.firecrawlKeychainAccount)
        state.hasFirecrawlKey = !(stored ?? "").isEmpty
    }

    private func saveFirecrawlKey() {
        let trimmed = state.firecrawlKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try KeychainService.shared.saveKey(trimmed, account: PearlConfig.firecrawlKeychainAccount)
            state.firecrawlKeyInput = ""
            state.firecrawlKeyStatusMessage = "Firecrawl key saved to Keychain."
        } catch {
            state.firecrawlKeyStatusMessage = "Could not save key: \(error.localizedDescription)"
        }
        refreshFirecrawlKeyStatus()
    }

    private func removeFirecrawlKey() {
        do {
            try PearlConfig.clearFirecrawlKey()
            state.firecrawlKeyStatusMessage = "Firecrawl key removed."
        } catch {
            state.firecrawlKeyStatusMessage = "Could not remove key: \(error.localizedDescription)"
        }
        state.firecrawlKeyInput = ""
        refreshFirecrawlKeyStatus()
    }

    private func openSystemSettingsPane(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Memory

    private func makeMemoryViewer() throws -> MemoryViewer {
        let store = try MemoryStore()
        let gate = try LearningGate(store: store)
        return MemoryViewer(store: store, gate: gate)
    }

    private func loadMemoryStats() {
        Task {
            do {
                let stats = try await makeMemoryViewer().getStats()
                await MainActor.run {
                    self.state.factCount = stats.factCount
                    self.state.profileByteCount = stats.profileByteCount
                    self.state.schemaVersion = stats.schemaVersion
                }
            } catch {
                // Zero stats until the memory store has been created.
            }
        }
    }

    private func loadFacts() {
        Task {
            do {
                let export = try await makeMemoryViewer().exportAll()
                await MainActor.run { self.state.storedFacts = export.facts }
            } catch {
                await MainActor.run { self.state.statusMessage = "Could not read memory: \(error.localizedDescription)" }
            }
        }
    }

    private func forgetFact(_ fact: MemoryFact) {
        Task {
            do {
                _ = try await makeMemoryViewer().forget(factId: fact.id)
                await MainActor.run {
                    self.state.storedFacts.removeAll { $0.id == fact.id }
                    self.state.factCount = max(0, self.state.factCount - 1)
                    self.state.statusMessage = "Forgot one fact."
                }
            } catch {
                await MainActor.run { self.state.statusMessage = "Could not forget fact: \(error.localizedDescription)" }
            }
        }
    }

    private func exportMemoryJSON() {
        Task {
            do {
                let json = try await makeMemoryViewer().exportJSON()
                await MainActor.run {
                    let savePanel = NSSavePanel()
                    savePanel.allowedContentTypes = [.json]
                    savePanel.nameFieldStringValue = "pearl_memory_export.json"
                    if savePanel.runModal() == .OK, let url = savePanel.url {
                        try? json.write(to: url, atomically: true, encoding: .utf8)
                        state.statusMessage = "Exported memory to \(url.lastPathComponent)"
                    }
                }
            } catch {
                await MainActor.run {
                    state.statusMessage = "Failed to export: \(error.localizedDescription)"
                }
            }
        }
    }

    private func wipeMemory() {
        Task {
            do {
                let store = try MemoryStore()
                try await store.clearAllFacts()
                await MainActor.run {
                    self.state.factCount = 0
                    self.state.profileByteCount = 0
                    self.state.storedFacts = []
                    self.state.statusMessage = "All memory facts forgotten."
                }
            } catch {
                await MainActor.run {
                    self.state.statusMessage = "Wipe failed: \(error.localizedDescription)"
                }
            }
        }
    }

    private func clearHistory() {
        Task {
            await SessionManager.shared.clearSession()
            await MainActor.run { self.state.statusMessage = "Conversation history cleared." }
        }
    }
}
