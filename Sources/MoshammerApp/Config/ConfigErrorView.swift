#if canImport(UIKit)
import MoshammerConfig
import SwiftUI

/// `config.toml` cannot be used. Lists every issue with its path, and never touches the file:
/// the choices are to fix it and retry, or to run with the built-in defaults (read-only).
struct ConfigErrorView: View {
    @ObservedObject var app: AppModel
    let failure: AppModel.ConfigFailure

    private var errors: [ConfigIssue] { failure.issues.filter { $0.severity == .error } }
    private var warnings: [ConfigIssue] { failure.issues.filter { $0.severity == .warning } }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("The config file could not be loaded", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline)
                        .foregroundStyle(Color.warningText)
                    Text(failure.summary)
                        .font(.subheadline)
                        .textSelection(.enabled)
                }
                if !errors.isEmpty {
                    Section("Errors") {
                        ForEach(Array(errors.enumerated()), id: \.offset) { _, issue in
                            ConfigIssueRow(issue: issue)
                        }
                    }
                }
                if !warnings.isEmpty {
                    Section("Warnings") {
                        ForEach(Array(warnings.enumerated()), id: \.offset) { _, issue in
                            ConfigIssueRow(issue: issue)
                        }
                    }
                }
                if !app.sessions.sessions.isEmpty {
                    // A file that broke while sessions were open: they run on with the last
                    // good settings (ADR 0013) and must stay reachable from here.
                    Section {
                        Button("Back to the open sessions") { app.sessions.showTerminal() }
                    } footer: {
                        Text("Open sessions keep the settings of the last config that loaded.")
                    }
                }
                Section {
                    Button("Retry") { app.reloadConfig() }
                    Button("Open defaults (file untouched)") { app.openDefaults() }
                } footer: {
                    Text(
                        "The file is config.toml in the Files app under On My iPhone › Moshammer. Fix it there (or replace it with config.toml.bak), then tap Retry. With the defaults open, nothing is saved and the file stays as it is."
                    )
                }
            }
            .navigationTitle("Moshammer")
        }
    }
}

/// One config issue: the path in the file, then the message.
struct ConfigIssueRow: View {
    let issue: ConfigIssue

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !issue.path.isEmpty {
                Text(issue.path)
                    .font(.footnote.monospaced())
                    .foregroundStyle(issue.severity == .error ? Color.errorText : Color.warningText)
            }
            Text(issue.message)
                .font(.subheadline)
        }
        .textSelection(.enabled)
    }
}
#endif
