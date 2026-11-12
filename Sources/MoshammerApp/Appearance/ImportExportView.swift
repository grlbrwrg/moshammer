#if canImport(UIKit)
import MoshammerConfig
import SessionKit
import SwiftUI
import UniformTypeIdentifiers

/// Export the whole config or one key bar, gesture map or theme as a `.toml` file through the
/// share sheet; import such a file (or pasted text) after a preview of what it would change.
struct ImportExportView: View {
    @ObservedObject var app: AppModel

    struct Source: Identifiable {
        let id = UUID()
        var name: String
        var text: String
    }

    @State private var export: ExportFile?
    @State private var picking = false
    @State private var source: Source?
    @State private var problem: Notice?
    /// What the preview sheet decided; saved once the sheet is gone, so that the save's
    /// alerts (comments, read-only) can appear on this screen.
    @State private var pending: Configuration?
    /// The Keychain backup that "Restore backup…" is about, once read and validated.
    @State private var restoring: RestoreCandidate?
    @State private var restoreIssues: RestoreProblem?
    @State private var confirmingBackupDelete = false

    private struct RestoreCandidate {
        var backup: ConfigBackupStore.Backup
        var configuration: Configuration
    }

    private struct RestoreProblem: Identifiable {
        let id = UUID()
        var text: String
        var summary: String
        var issues: [ConfigIssue]
    }

    /// `.toml` has no system type, so the picker also allows plain text and any other file;
    /// what is not UTF-8 text is refused after reading.
    private static let importTypes: [UTType] =
        [UTType(filenameExtension: "toml"), .plainText, .text, .data].compactMap { $0 }
    /// Larger files are not configs.
    private static let maxImportBytes = 1 << 20

    var body: some View {
        Form {
            Section {
                Button {
                    share(.wholeConfig)
                } label: {
                    Label("Everything (config.toml)", systemImage: "doc.text")
                }
                exportMenu("One key bar", "keyboard", app.configuration.keyBars.map { ($0.name, ExportItem.keyBar($0.id)) })
                exportMenu(
                    "One gesture map", "hand.draw",
                    app.configuration.gestureMaps.map { ($0.name, ExportItem.gestureMap($0.id)) })
                exportMenu("One theme", "paintpalette", app.configuration.themes.map { ($0.name, ExportItem.theme($0.id)) })
                exportMenu("One menu", "ellipsis.circle", app.configuration.menus.map { ($0.name, ExportItem.menu($0.id)) })
            } header: {
                Text("Export")
            } footer: {
                Text(
                    "Opens the share sheet with a .toml file: AirDrop it, save it to Files, send it. A key bar, gesture map or menu comes with the Zellij actions it uses. Keys and passwords are never part of an export; hosts (in “Everything”) are."
                )
            }

            Section {
                Button {
                    picking = true
                } label: {
                    Label("Choose a file…", systemImage: "folder")
                }
                Button {
                    paste()
                } label: {
                    Label("Paste from clipboard", systemImage: "doc.on.clipboard")
                }
            } header: {
                Text("Import")
            } footer: {
                Text(
                    "You see what would be added or changed before anything is saved. Importing merges into your settings; a whole config can also replace everything. Either way the previous file is kept as config.toml.bak."
                )
            }
            backupSection
        }
        .navigationTitle("Import and export")
        .confirmationDialog(
            "Replace all settings with the backup?",
            isPresented: Binding(get: { restoring != nil }, set: { if !$0 { restoring = nil } }), titleVisibility: .visible,
            presenting: restoring
        ) { candidate in
            Button("Replace everything", role: .destructive) {
                app.restore(candidate.backup, configuration: candidate.configuration)
            }
            Button("Cancel", role: .cancel) {}
        } message: { candidate in
            Text(
                "Backup of \(candidate.backup.metadata.savedAt.formatted(date: .abbreviated, time: .shortened)): \(candidate.backup.metadata.contentsText). Your hosts, key bars, gesture maps, themes and app settings are replaced. The current file is kept as config.toml.bak. Keys stay; saved passwords of hosts that are not in the backup are removed from the Keychain."
            )
        }
        .confirmationDialog("Delete the backup in the Keychain?", isPresented: $confirmingBackupDelete, titleVisibility: .visible) {
            Button("Delete backup", role: .destructive) { app.deleteBackup() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your current settings are not touched. A new backup is written with the next change you save.")
        }
        .sheet(item: $restoreIssues) { problem in
            NavigationStack {
                List {
                    Section {
                        Text(problem.summary).font(.subheadline).textSelection(.enabled)
                        ForEach(Array(problem.issues.filter { $0.severity == .error }.enumerated()), id: \.offset) { _, issue in
                            ConfigIssueRow(issue: issue)
                        }
                    } header: {
                        Label("The backup cannot be restored", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.errorText)
                    }
                    Section {
                        Button("Save backup as file") {
                            restoreIssues = nil
                            app.saveBackupAsFile(problem.text)
                        }
                    } footer: {
                        Text("Writes it as \(ConfigBackupPlanner.rescueFileName) into the Files app (On My iPhone › Moshammer). Nothing else changes.")
                    }
                }
                .navigationTitle("Backup")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Close") { restoreIssues = nil } }
                }
            }
        }
        .sheet(item: $export, onDismiss: ExportFile.removeAll) { ActivityView(items: [$0.url]) }
        .fileImporter(isPresented: $picking, allowedContentTypes: Self.importTypes) { result in
            switch result {
            case .success(let url): read(url)
            case .failure(let error):
                problem = Notice(title: "File not opened", message: error.localizedDescription)
            }
        }
        .background {
            Color.clear
                .sheet(item: $source, onDismiss: applyPending) { source in
                    ImportPreviewSheet(configuration: app.configuration, source: source) { pending = $0 }
                }
        }
        .alert(
            problem?.title ?? "", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } }),
            presenting: problem
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { notice in
            Text(notice.message)
        }
    }

    @ViewBuilder private var backupSection: some View {
        Section {
            if let metadata = app.backupMetadata {
                LabeledContent("Last backup", value: metadata.savedAt.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("Contains", value: metadata.contentsText)
                if let hosts = metadata.knownHostCount, hosts > 0 {
                    LabeledContent("Known hosts", value: "\(hosts)")
                }
                Button("Restore backup…") { restoreTapped() }
                Button("Delete backup", role: .destructive) { confirmingBackupDelete = true }
            } else {
                Text("No backup yet. One is written with the next change you save.")
                    .foregroundStyle(.secondary)
            }
            if let note = app.backupNote {
                Label(note, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(Color.warningText)
            }
        } header: {
            Text("Backup in Keychain")
        } footer: {
            Text(
                "Every time the settings are saved or loaded, a copy goes into this iPhone's Keychain, together with the host keys you confirmed (public data). The Keychain outlives the app: delete Moshammer, install it again, and it offers to restore the copy. The settings hold no secrets; your SSH keys and saved passwords are separate Keychain items and survive a reinstall as well. The copy stays on this iPhone and is not part of iCloud."
            )
        }
    }

    private func restoreTapped() {
        Task {
            guard let (backup, check) = await app.loadBackup() else {
                problem = Notice(title: "No backup", message: "The Keychain has no backup any more.")
                return
            }
            switch check {
            case .valid(let loaded):
                if loaded.configuration == app.configuration {
                    problem = Notice(title: "Nothing to restore", message: "The backup is identical to your settings.")
                } else {
                    restoring = RestoreCandidate(backup: backup, configuration: loaded.configuration)
                }
            case .invalid(let summary, let issues):
                restoreIssues = RestoreProblem(text: backup.text, summary: summary, issues: issues)
            }
        }
    }

    @ViewBuilder private func exportMenu(_ title: String, _ symbol: String, _ items: [(String, ExportItem)]) -> some View {
        if !items.isEmpty {
            Menu {
                ForEach(items, id: \.1) { name, item in
                    Button(name) { share(item) }
                }
            } label: {
                Label(title, systemImage: symbol)
            }
        }
    }

    private func share(_ item: ExportItem) {
        if let file = ExportFile.make(item, from: app.configuration) {
            export = file
        } else {
            problem = Notice(title: "Not exported", message: "The file could not be written.")
        }
    }

    private func read(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            guard data.count <= Self.maxImportBytes else {
                problem = Notice(title: "File too large", message: "A Moshammer config is a small text file; this one has \(data.count / 1024) KB.")
                return
            }
            guard let text = String(data: data, encoding: .utf8) else {
                problem = Notice(title: "Not a text file", message: "“\(url.lastPathComponent)” is not UTF-8 text.")
                return
            }
            source = Source(name: url.lastPathComponent, text: text)
        } catch {
            problem = Notice(title: "File not read", message: error.localizedDescription)
        }
    }

    private func paste() {
        guard let text = AppLockController.withSystemPromptExpected({ UIPasteboard.general.string }), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            problem = Notice(title: "Nothing to paste", message: "The clipboard has no text.")
            return
        }
        guard text.utf8.count <= Self.maxImportBytes else {
            problem = Notice(title: "Too much text", message: "A Moshammer config is a small text file.")
            return
        }
        source = Source(name: "Clipboard", text: text)
    }

    private func applyPending() {
        guard let new = pending else { return }
        pending = nil
        app.apply(new)
    }
}

/// What an import would do, with the choices that shape it. Nothing is saved here: "Import"
/// hands the resulting configuration back. Also used by the config sync's "Keep both".
struct ImportPreviewSheet: View {
    let configuration: Configuration
    let source: ImportExportView.Source
    let onImport: (Configuration) -> Void

    private enum Mode: Hashable {
        case merge, replace
    }

    private enum Policy: String, CaseIterable {
        case rename, replace, skip

        var value: IDCollisionPolicy {
            switch self {
            case .rename: .rename
            case .replace: .replace
            case .skip: .skip
            }
        }

        var title: String {
            switch self {
            case .rename: "Keep both (rename the imported one)"
            case .replace: "Replace mine"
            case .skip: "Keep mine"
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var mode = Mode.merge
    @State private var policy = Policy.rename
    @State private var confirmingReplace = false

    private var isWholeConfig: Bool { Configuration.looksLikeWholeConfig(source.text) }

    private var merge: Result<ImportPreview, ConfigError> {
        do {
            return .success(try configuration.previewImport(source.text, policy: policy.value))
        } catch {
            return .failure(error)
        }
    }

    private var replacement: Result<LoadedConfig, ConfigError> {
        do {
            return .success(try Configuration.replacement(from: source.text))
        } catch {
            return .failure(error)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("From", value: source.name)
                    if isWholeConfig {
                        Picker("Import", selection: $mode) {
                            Text("Merge into my settings").tag(Mode.merge)
                            Text("Replace everything").tag(Mode.replace)
                        }
                    }
                } footer: {
                    if isWholeConfig {
                        Text(
                            mode == .merge
                                ? "Merging adds the file's hosts, key bars, gesture maps, themes and Zellij actions to yours. Its app settings are ignored."
                                : "Replacing makes the file your whole configuration, app settings included. Everything you have now goes to config.toml.bak.")
                    }
                }
                switch mode {
                case .merge: mergeSections
                case .replace: replaceSections
                }
            }
            .navigationTitle("Import")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(mode == .replace ? "Replace…" : "Import") { importTapped() }
                        .disabled(!canImport)
                }
            }
            .confirmationDialog(
                "Replace all settings with “\(source.name)”?", isPresented: $confirmingReplace, titleVisibility: .visible
            ) {
                Button("Replace everything", role: .destructive) {
                    if case .success(let loaded) = replacement { finish(loaded.configuration) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Your hosts, key bars, gesture maps, themes and app settings are replaced. The current file is kept as config.toml.bak. Keys stay; saved passwords of hosts that are not in the new config are removed from the Keychain.")
            }
        }
    }

    // MARK: Merge

    @ViewBuilder private var mergeSections: some View {
        switch merge {
        case .success(let preview):
            Section {
                Picker("If something has the same id", selection: $policy) {
                    ForEach(Policy.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            } footer: {
                Text(
                    preview.collisionCount == 0
                        ? "Nothing in the file collides with your settings."
                        : "\(preview.collisionCount) \(preview.collisionCount == 1 ? "item has" : "items have") an id you already use, with different content. Identical items are never duplicated.")
            }
            Section {
                ForEach(preview.lines) { line in
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(line.name).font(.body.monospaced())
                            Text(line.kindTitle).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                        Text(line.outcomeText)
                            .font(.subheadline)
                            .foregroundStyle(line.isCollision ? Color.warningText : Color.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
            } header: {
                Text("What will happen")
            } footer: {
                Text(preview.summary + (preview.changeCount == 0 ? ". Nothing would change." : "."))
            }
            warningsSection(preview.result.warnings)
        case .failure(let error):
            errorSection(error)
        }
    }

    // MARK: Replace

    @ViewBuilder private var replaceSections: some View {
        switch replacement {
        case .success(let loaded):
            let new = loaded.configuration
            Section {
                countRow("Hosts", new.profiles.count, configuration.profiles.count)
                countRow("Key bars", new.keyBars.count, configuration.keyBars.count)
                countRow("Gesture maps", new.gestureMaps.count, configuration.gestureMaps.count)
                countRow("Themes", new.themes.count, configuration.themes.count)
                countRow("Menus", new.menus.count, configuration.menus.count)
                countRow("Zellij actions", new.zellijActions.count, configuration.zellijActions.count)
            } header: {
                Text("The file contains")
            } footer: {
                Text(new == configuration ? "It is identical to your settings: nothing would change." : "In brackets: what you have now.")
            }
            warningsSection(loaded.warnings)
        case .failure(let error):
            errorSection(error)
        }
    }

    private func countRow(_ title: String, _ new: Int, _ old: Int) -> some View {
        LabeledContent(title, value: "\(new) (\(old))")
    }

    // MARK: Shared

    @ViewBuilder private func warningsSection(_ warnings: [ConfigIssue]) -> some View {
        if !warnings.isEmpty {
            Section("Warnings (imported anyway)") {
                ForEach(Array(warnings.enumerated()), id: \.offset) { _, issue in
                    ConfigIssueRow(issue: issue)
                }
            }
        }
    }

    @ViewBuilder private func errorSection(_ error: ConfigError) -> some View {
        Section {
            if error.issues.isEmpty {
                Text(error.description)
                    .font(.subheadline)
                    .textSelection(.enabled)
            } else {
                ForEach(Array(error.issues.enumerated()), id: \.offset) { _, issue in
                    ConfigIssueRow(issue: issue)
                }
            }
        } header: {
            Label("Cannot be imported", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.errorText)
        } footer: {
            Text(
                mode == .merge
                    ? "Paths count from 0 in the order of the file; entries of your own settings come first. Nothing was changed."
                    : "Paths count from 0 in the order of the file. Nothing was changed.")
        }
    }

    private var canImport: Bool {
        switch mode {
        case .merge:
            if case .success(let preview) = merge { return preview.changeCount > 0 }
            return false
        case .replace:
            if case .success(let loaded) = replacement { return loaded.configuration != configuration }
            return false
        }
    }

    private func importTapped() {
        switch mode {
        case .merge:
            if case .success(let preview) = merge { finish(preview.result.configuration) }
        case .replace:
            confirmingReplace = true
        }
    }

    private func finish(_ new: Configuration) {
        onImport(new)
        dismiss()
    }
}
#endif
