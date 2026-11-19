import SwiftUI
import PearlCore
import PearlTools

/// Settings → Agent: enable agent mode, step budget, per-app policy, kill switch and unfinished runs.
struct AgentSettingsView: View {
    @State private var enabled = AgentSettings.isEnabled
    @State private var maxSteps = AgentSettings.maxSteps
    @State private var policy = ComputerUsePolicy.load()
    @State private var newDeniedApp = ""
    @State private var unfinished: [AgentRunRecord] = []
    @State private var status: String?

    var body: some View {
        Form {
            Section(header: Label("Agent Mode", systemImage: "wand.and.stars")) {
                Toggle("Enable agent mode", isOn: $enabled)
                    .onChange(of: enabled) { _, newValue in
                        AgentSettings.isEnabled = newValue
                    }
                Stepper(value: $maxSteps, in: AgentSettings.maxStepsRange) {
                    Text("Max steps per task: \(maxSteps)")
                }
                .onChange(of: maxSteps) { _, newValue in
                    AgentSettings.maxSteps = newValue
                }
                Text("Pearl plans a goal, acts on your Mac, checks each step and reports back.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(header: Label("Always Confirm", systemImage: "hand.raised")) {
                Text("Pearl always asks before sending or posting, deleting, buying or paying, changing settings or accounts, running shell commands, or anything irreversible. It never types into password or secure fields.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(header: Label("Denied Apps", systemImage: "app.badge.checkmark")) {
                if policy.deniedApps.isEmpty {
                    Text("No apps are denied.").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(policy.deniedApps.enumerated()), id: \.offset) { index, app in
                        HStack {
                            Text(app)
                            Spacer()
                            Button(role: .destructive) {
                                policy.deniedApps.remove(at: index)
                                savePolicy()
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove \(app) from the denied list")
                        }
                    }
                }
                HStack {
                    TextField("App name or bundle ID", text: $newDeniedApp)
                        .onSubmit(addDeniedApp)
                    Button("Add", action: addDeniedApp)
                        .disabled(newDeniedApp.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Text("Typing is also blocked in: \(policy.setTextDeniedApps.joined(separator: ", "))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Restore Defaults") {
                    policy = .defaultPolicy
                    savePolicy()
                }
            }

            Section(header: Label("Kill Switch", systemImage: "stop.circle")) {
                LabeledContent("Stop all agent tasks") {
                    Text("Ctrl+Opt+.")
                        .font(.system(.body, design: .monospaced))
                }
                Text("Ctrl+Opt+Space toggles the HUD. During a task it collapses or reopens the plan card. Escape on the plan card asks before stopping.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(header: Label("Unfinished Runs", systemImage: "clock.arrow.circlepath")) {
                if unfinished.isEmpty {
                    Text("No unfinished runs.").foregroundStyle(.secondary)
                } else {
                    ForEach(unfinished) { run in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(run.goal).lineLimit(2)
                                Text(run.updatedAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Resume") { resume(run) }
                            Button("Discard", role: .destructive) { discard(run) }
                        }
                    }
                }
                if let status {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
                Button("Refresh") { reloadUnfinished() }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            reloadUnfinished()
        }
    }

    // MARK: - Actions

    private func addDeniedApp() {
        let entry = newDeniedApp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !entry.isEmpty, !policy.deniedApps.contains(entry) else {
            newDeniedApp = ""
            return
        }
        policy.deniedApps.append(entry)
        newDeniedApp = ""
        savePolicy()
    }

    private func savePolicy() {
        policy.save()
    }

    private func reloadUnfinished() {
        Task {
            let runs = await AgentController.shared?.unfinishedRuns() ?? []
            unfinished = runs
        }
    }

    private func resume(_ run: AgentRunRecord) {
        Task {
            status = await AgentController.shared?.resume(runID: run.id) ?? "Agent mode is not available."
            reloadUnfinished()
        }
    }

    private func discard(_ run: AgentRunRecord) {
        Task {
            status = await AgentController.shared?.discard(runID: run.id) ?? "Agent mode is not available."
            reloadUnfinished()
        }
    }
}
