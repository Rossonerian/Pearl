import AppKit
import Combine
import PearlVoice
import SwiftUI

/// Install status for the optional neural voice and its one-time Terminal command.
/// Shared by Settings → Voice and the onboarding Voice step.
struct NeuralVoiceInstallCard: View {
    @State private var installed = NeuralTTSEngine.isInstalled
    @State private var copied = false

    /// Re-checks installation while visible, so the status updates once the installer finishes.
    private let installWatch = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("Neural voice") {
                Label(installed ? "Installed" : "Not installed",
                      systemImage: installed ? "checkmark.circle.fill" : "arrow.down.circle")
                    .foregroundStyle(installed ? .green : .orange)
            }

            if !installed {
                Text("Optional one-time download, about 350 MB. After that it runs entirely on this Mac. Paste this command into Terminal:")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let command = NeuralTTSEngine.installCommand {
                    HStack(alignment: .top, spacing: 8) {
                        Text(command)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.12)))
                            .accessibilityLabel("Install command")
                            .accessibilityValue(command)

                        Button(copied ? "Copied" : "Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(command, forType: .string)
                            copied = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel("Copy install command")
                    }
                } else {
                    Text("The voice installer was not found in this build. Run scripts/install_voice.sh from the Pearl source repository.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onAppear { installed = NeuralTTSEngine.isInstalled }
        .onReceive(installWatch) { _ in
            if !installed {
                installed = NeuralTTSEngine.isInstalled
            }
        }
    }
}
