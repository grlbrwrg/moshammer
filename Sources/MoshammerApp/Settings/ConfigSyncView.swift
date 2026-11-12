#if canImport(UIKit)
import MoshammerConfig
import SessionKit
import SwiftUI

/// Settings › Config sync (ADR 0017): keep config.toml as a file on one of the hosts, so a
/// coding agent there can edit it. The phone is the validator: "Check now" fetches the
/// file and says whether it is valid; a valid change is shown and applied only after a tap.
struct ConfigSyncView: View {
    @ObservedObject var app: AppModel
    @ObservedObject private var sync: ConfigSyncController

    @State private var profileID = ""
    @State private var path = ""
    @State private var pathProblem: String?
    @State private var copied: String?
    @State private var confirmingOverwrite = false
    @State private var mergeSource: ImportExportView.Source?
    @State private var mergeResult: Configuration?

    init(app: AppModel) {
        self.app = app
        self.sync = app.sync
    }

    private var enabled: Binding<Bool> {
        Binding(get: { sync.settings.enabled }, set: { sync.setEnabled($0) })
    }

    private var targetChanged: Bool {
        profileID != (sync.settings.profileID ?? "") || path.trimmingCharacters(in: .whitespaces) != sync.settings.remotePath
    }

    private var isReady: Bool {
        if case .ready = sync.target { return sync.settings.enabled }
        return false
    }

    var body: some View {
        Form {
            Section {
                Toggle("Sync config with a host", isOn: enabled)
            } footer: {
                Text(
                    "Keeps a copy of config.toml as a plain TOML file on one of your hosts, so that a coding agent there (Claude Code and the like) can change your key bars, gestures, themes and hosts. Changes you make on the iPhone are sent to the host. Changes made on the host are never applied by themselves: you see what changed and tap Apply.\n\nOnly config.toml is synced. Keys, passwords and known hosts never leave the iPhone. Turning this off leaves both files as they are."
                )
            }

            if sync.settings.enabled {
                targetSection
                if case .endpointChanged(_, let was, let now) = sync.target {
                    Section {
                        Label("The sync host's address changed", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.warningText)
                        LabeledContent("Was", value: was)
                        LabeledContent("Now", value: now)
                        Button("Sync with the new address") { sync.confirmEndpoint() }
                    } footer: {
                        Text("The sync is paused until you confirm, so that a changed config cannot send your settings somewhere else.")
                    }
                }
                if isReady {
                    setupSection
                    statusSection
                    pendingSections
                }
            }

            Section {
                Text(
                    "Whoever can write that file on the host can propose changes to your terminal: hosts, startup commands and the text your key bar buttons type. That is why nothing from the host is applied without your review, and why changes to connections, commands, the clipboard and link rules and the app lock are marked as sensitive and listed first. The sync's own settings (host, path, on or off) are not part of config.toml, so a file from the host cannot change them."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            } header: {
                Text("Trust")
            }
        }
        .navigationTitle("Config sync")
        .onAppear {
            profileID = sync.settings.profileID ?? ""
            path = sync.settings.remotePath
        }
        .confirmationDialog(
            "Overwrite the file on the host with the iPhone's config?", isPresented: $confirmingOverwrite,
            titleVisibility: .visible
        ) {
            Button("Overwrite host file", role: .destructive) { sync.pushNow() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The host's version of \(sync.settings.remotePath) is replaced. Its changes are lost.")
        }
        .background {
            Color.clear
                .sheet(item: $mergeSource, onDismiss: applyMerge) { source in
                    ImportPreviewSheet(configuration: app.configuration, source: source) { mergeResult = $0 }
                }
        }
    }

    // MARK: Target

    @ViewBuilder private var targetSection: some View {
        Section {
            Picker("Host", selection: $profileID) {
                Text("Choose…").tag("")
                ForEach(app.configuration.profiles) { profile in
                    Text(profile.name).tag(profile.id)
                }
                if let id = sync.settings.profileID, app.configuration.profile(id: id) == nil {
                    Text("\(id) (deleted)").tag(id)
                }
            }
            TextField("Path on the host", text: $path)
                .font(.body.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.asciiCapable)
            if let pathProblem {
                Text(pathProblem).font(.footnote).foregroundStyle(Color.errorText)
            }
            if targetChanged {
                Button("Use this host and path") { saveTarget() }
                    .disabled(profileID.isEmpty || app.configuration.profile(id: profileID) == nil)
            }
            Button {
                copy(sync.settings.remotePath, as: "path")
            } label: {
                Label(copied == "path" ? "Copied" : "Copy path", systemImage: "doc.on.doc")
            }
        } header: {
            Text("Where")
        } footer: {
            Text(
                "The app signs in over SSH as the host is set up (its key, or its saved password); a Mosh host is reached over SSH as well. The host's key must be known already: open a session to it once. The path starts with ~/ (your home folder there) or /."
            )
        }
    }

    private func saveTarget() {
        if let problem = sync.setTarget(profileID: profileID, remotePath: path) {
            pathProblem = problem.userMessage
        } else {
            pathProblem = nil
            path = sync.settings.remotePath
        }
    }

    // MARK: Setup

    @ViewBuilder private var setupSection: some View {
        Section {
            if sync.settings.lastSyncedHash == nil {
                Text("1. Push your current config to the host. This creates the folder (only you can open it) and the file (only you can read it).")
                    .font(.subheadline)
            }
            Button {
                if sync.settings.lastSyncedHash == nil { sync.pushNow() } else { confirmingOverwrite = true }
            } label: {
                Label("Push current config to the host", systemImage: "arrow.up.doc")
            }
            .disabled(sync.isBusy)
            if sync.settings.lastSyncedHash == nil {
                Text("2. Check the connection: Check now should answer “Valid — no changes”.")
                    .font(.subheadline)
                Text("3. Copy the agent instructions and paste them to your coding agent on the host, together with what you want changed. They contain everything the agent needs: where the file is, its format, and how the change gets back to you.")
                    .font(.subheadline)
                Text("4. When the agent is done, come back here and tap Check now. You see what it changed, and Apply takes it over; open sessions follow at once.")
                    .font(.subheadline)
            }
            Button {
                copy(sync.agentInstructions, as: "instructions")
            } label: {
                Label(copied == "instructions" ? "Copied" : "Copy agent instructions", systemImage: "text.badge.plus")
            }
        } header: {
            Text(sync.settings.lastSyncedHash == nil ? "Set up" : "Host file")
        } footer: {
            if sync.settings.lastSyncedHash != nil {
                Text("Paste the instructions to a coding agent on the host with your request, for example “add a key bar button that types git status”. Then tap Check now.")
            }
        }
    }

    // MARK: Status

    @ViewBuilder private var statusSection: some View {
        Section {
            Button {
                sync.check(manual: true)
            } label: {
                HStack {
                    Label("Check now", systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    if sync.isBusy { ProgressView() }
                }
            }
            .disabled(sync.isBusy)
            Text(sync.statusLine)
                .font(.subheadline)
                .foregroundStyle(statusColor)
                .textSelection(.enabled)
            if let date = sync.settings.lastSyncedAt {
                LabeledContent("Last in sync", value: date.formatted(date: .abbreviated, time: .shortened))
            }
        } header: {
            Text("Check")
        } footer: {
            Text(
                "Check now fetches the file from the host and validates it here, whenever you like: you get “Valid” with the changes to review, or the list of problems to copy back to whoever edited the file. The app also checks by itself when it is opened or comes back to the foreground, at most every few minutes; if the host cannot be reached, it only says so here."
            )
        }
    }

    private var statusColor: Color {
        switch sync.outcome {
        case .remoteInvalid: .errorText
        case .review, .conflict, .pushPending, .remoteMissing, .needsFirstPush: .warningText
        default: .secondary
        }
    }

    // MARK: Review, problems, conflict

    @ViewBuilder private var pendingSections: some View {
        switch sync.outcome {
        case .review(let review):
            summarySections(review.changes, title: "Changes from the host")
            warningsSection(review.warnings)
            Section {
                Button("Apply") { sync.applyHostVersion() }
                    .font(.body.weight(.semibold))
                Button {
                    copy(review.copyText(remotePath: sync.settings.remotePath), as: "summary")
                } label: {
                    Label(copied == "summary" ? "Copied" : "Copy change summary", systemImage: "doc.on.doc")
                }
                Button("Discard: overwrite the host file with my config…", role: .destructive) { confirmingOverwrite = true }
            } footer: {
                Text("Apply makes the host's version your config (the current file is kept as config.toml.bak) and open sessions take it over at once. Until then nothing has changed on this iPhone.")
            }
        case .remoteInvalid(let invalid):
            Section {
                Label("The file on the host is not valid", systemImage: "xmark.octagon.fill")
                    .foregroundStyle(Color.errorText)
                Text(invalid.summary)
                    .font(.subheadline)
                    .textSelection(.enabled)
                ForEach(Array(invalid.issues.filter { $0.severity == .error }.enumerated()), id: \.offset) { _, issue in
                    ConfigIssueRow(issue: issue)
                }
            } footer: {
                Text("Nothing was applied; your config is unchanged. Paths count from 0 in the order of the file.")
            }
            Section {
                Button {
                    copy(invalid.copyText(remotePath: sync.settings.remotePath), as: "issues")
                } label: {
                    Label(copied == "issues" ? "Copied" : "Copy issues", systemImage: "doc.on.doc")
                }
                Button("Overwrite the host file with my config…", role: .destructive) { confirmingOverwrite = true }
            } footer: {
                Text("Copy issues gives you a message for the agent (or person) who edited the file: the file, every problem with its place, and what to do. After the fix, tap Check now.")
            }
        case .conflict(let conflict):
            Section {
                Label("Both versions changed", systemImage: "arrow.triangle.branch")
                    .foregroundStyle(Color.warningText)
                Text(
                    conflict.hostChanges == nil
                        ? "The host already has a different config file. Below: what taking the host's version would change here."
                        : "Since the last sync the config changed on the iPhone and on the host. Nothing is merged automatically."
                )
                .font(.subheadline)
            }
            if let host = conflict.hostChanges, let phone = conflict.phoneChanges {
                summarySections(host, title: "Changed on the host")
                summarySections(phone, title: "Changed on the iPhone")
            } else {
                summarySections(conflict.difference, title: "Host version compared with yours")
            }
            warningsSection(conflict.warnings)
            Section {
                Button("Use host version") { sync.applyHostVersion() }
                Button("Use phone version (overwrite host)…", role: .destructive) { confirmingOverwrite = true }
                Button("Keep both (merge)…") { keepBoth() }
            } footer: {
                Text(
                    "Use host version replaces your config (kept as config.toml.bak). Use phone version replaces the host's file. Keep both saves the host's version as \(ConfigSyncController.hostVersionFileName) in the Files app and opens the import preview, where you choose what to take over; afterwards send the merged config with Use phone version."
                )
            }
        default:
            EmptyView()
        }
    }

    @ViewBuilder private func summarySections(_ summary: ConfigChangeSummary, title: String) -> some View {
        let limited = summary.limited()
        Section {
            if limited.isEmpty { Text("No changes").foregroundStyle(.secondary) }
            ForEach(limited.groups) { group in
                VStack(alignment: .leading, spacing: 6) {
                    Text(group.title).font(.subheadline.weight(.semibold))
                    ForEach(Array(group.lines.enumerated()), id: \.offset) { _, line in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            if line.sensitive {
                                Image(systemName: "exclamationmark.shield.fill")
                                    .foregroundStyle(Color.warningText)
                                    .accessibilityLabel("Sensitive")
                            }
                            Text(line.text)
                                .font(.footnote)
                                .foregroundStyle(line.sensitive ? Color.primary : Color.secondary)
                        }
                    }
                }
                .textSelection(.enabled)
                .accessibilityElement(children: .combine)
            }
        } header: {
            Text(title)
        } footer: {
            Text(summary.headline + (summary.sensitiveCount > 0 ? ". Marked lines change where the app connects, what it runs, or what it allows." : "."))
        }
    }

    @ViewBuilder private func warningsSection(_ warnings: [ConfigIssue]) -> some View {
        if !warnings.isEmpty {
            Section("Warnings in the host's file") {
                ForEach(Array(warnings.enumerated()), id: \.offset) { _, issue in
                    ConfigIssueRow(issue: issue)
                }
            }
        }
    }

    // MARK: Actions

    private func copy(_ text: String, as what: String) {
        sync.copy(text)
        copied = what
        Task {
            try? await Task.sleep(for: .seconds(2))
            if copied == what { copied = nil }
        }
    }

    private func keepBoth() {
        guard let text = sync.saveHostVersionAsFile() else {
            app.notice = Notice(title: "Not saved", message: "The host's version could not be written to the Files app.")
            return
        }
        mergeSource = ImportExportView.Source(name: "Host version (\(ConfigSyncController.hostVersionFileName))", text: text)
    }

    private func applyMerge() {
        guard let new = mergeResult else { return }
        mergeResult = nil
        app.apply(new)
    }
}
#endif
