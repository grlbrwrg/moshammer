#if canImport(UIKit)
import MoshammerConfig
import SessionKit
import SwiftUI

/// First launch of a reinstalled app: there is no config.toml, but the Keychain still has
/// the last one (ADR 0017). Restore it, or start fresh. Nothing is written before the choice.
struct ConfigRestoreView: View {
    @ObservedObject var app: AppModel
    let prompt: AppModel.RestorePrompt

    private var metadata: ConfigBackupMetadata { prompt.metadata }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("Restore your Moshammer settings?", systemImage: "arrow.counterclockwise.circle.fill")
                        .font(.headline)
                    Text(
                        "This iPhone's Keychain has a backup of the settings of an earlier installation of Moshammer."
                    )
                    .font(.subheadline)
                }
                Section("The backup") {
                    LabeledContent("Saved", value: metadata.savedAt.formatted(date: .abbreviated, time: .shortened))
                    LabeledContent("Hosts", value: "\(metadata.profileCount)")
                    LabeledContent("Key bars", value: "\(metadata.keyBarCount)")
                    LabeledContent("Themes", value: "\(metadata.themeCount)")
                    if let hosts = metadata.knownHostCount, hosts > 0 {
                        LabeledContent("Known hosts", value: "\(hosts)")
                    }
                    LabeledContent("Written by version", value: metadata.appVersion)
                }
                switch prompt.check {
                case .valid(let loaded):
                    Section {
                        Button("Restore") { app.restoreOfferedBackup() }
                            .font(.body.weight(.semibold))
                        Button("Start fresh") { app.startFreshInsteadOfRestoring() }
                    } footer: {
                        Text(
                            "Restore brings back hosts, key bars, gesture maps, themes and app settings, and the host keys you had confirmed. The settings hold no secrets: your SSH keys and saved passwords are separate Keychain items and are still there either way.\n\nStart fresh begins with the defaults. The backup stays in the Keychain until you first change a setting; until then you can still restore it under Settings › Import and export."
                        )
                    }
                    if !loaded.warnings.isEmpty {
                        Section("Warnings (restored anyway)") {
                            ForEach(Array(loaded.warnings.enumerated()), id: \.offset) { _, issue in
                                ConfigIssueRow(issue: issue)
                            }
                        }
                    }
                case .invalid(let summary, let issues):
                    Section {
                        Label("This backup cannot be restored as it is", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.warningText)
                        Text(summary)
                            .font(.subheadline)
                            .textSelection(.enabled)
                        ForEach(Array(issues.filter { $0.severity == .error }.enumerated()), id: \.offset) { _, issue in
                            ConfigIssueRow(issue: issue)
                        }
                    }
                    Section {
                        Button("Save backup as file") { app.saveBackupAsFile() }
                        Button("Start fresh") { app.startFreshInsteadOfRestoring() }
                    } footer: {
                        Text(
                            "Save backup as file writes it as \(ConfigBackupPlanner.rescueFileName) into the Files app (On My iPhone › Moshammer), so nothing is lost; you can fix it there and import it later. Start fresh begins with the defaults; the backup stays in the Keychain until you first change a setting."
                        )
                    }
                }
            }
            .navigationTitle("Moshammer")
        }
        .modifier(ConfigSaveAlerts(app: app))
    }
}
#endif
