#if canImport(UIKit)
import MoshammerConfig
import SwiftUI

/// The `[zellij_actions]` table: names for the keys Zellij expects, which key bar buttons and
/// gestures then use as `{ zellij = "name" }`. Each change is saved when its sheet closes.
struct ZellijActionsView: View {
    @ObservedObject var app: AppModel

    private struct Editing: Identifiable {
        /// `nil` = a new entry.
        var name: String?
        var id: String { name ?? "\u{0}new" }
    }

    @State private var editing: Editing?
    /// The change of the sheet that just closed; applied once it is gone, so that the save's
    /// alerts (comments, read-only) can appear.
    @State private var pending: Configuration?
    @State private var blocked: Notice?

    private var names: [String] { app.configuration.zellijActions.keys.sorted() }

    private var missingDefaults: [String] {
        Presets.zellijActions.keys.sorted().filter { app.configuration.zellijActions[$0] == nil }
    }

    var body: some View {
        List {
            Section {
                ForEach(names, id: \.self) { name in
                    Button {
                        editing = Editing(name: name)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(name).font(.body.monospaced())
                            Text(app.configuration.zellijActions[name]?.summary ?? "")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button("Delete", role: .destructive) { delete(name) }
                    }
                }
            } footer: {
                Text(
                    "The defaults follow Zellij \(Presets.zellijVersionChecked)'s standard key bindings. If you changed Zellij's bindings, change these to match. Only keys, text and sequences are possible here: they are sent to Zellij as typed input."
                )
            }
            if !missingDefaults.isEmpty {
                Section {
                    Button("Add the missing defaults (\(missingDefaults.joined(separator: ", ")))") {
                        var new = app.configuration
                        for name in missingDefaults { new.zellijActions[name] = Presets.zellijActions[name] }
                        app.apply(new)
                    }
                }
            }
        }
        .navigationTitle("Zellij actions")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    editing = Editing(name: nil)
                } label: {
                    Label("Add", systemImage: "plus")
                }
            }
        }
        .sheet(item: $editing, onDismiss: applyPending) { item in
            ZellijActionSheet(configuration: app.configuration, name: item.name) { pending = $0 }
        }
        .alert(
            blocked?.title ?? "", isPresented: Binding(get: { blocked != nil }, set: { if !$0 { blocked = nil } }),
            presenting: blocked
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { notice in
            Text(notice.message)
        }
    }

    private func applyPending() {
        guard let new = pending else { return }
        pending = nil
        app.apply(new)
    }

    private func delete(_ name: String) {
        if let reason = app.configuration.zellijDeleteBlocker(name) {
            blocked = Notice(title: "“\(name)” is in use", message: reason)
            return
        }
        var new = app.configuration
        if new.deleteZellijAction(name) { app.apply(new) }
    }
}

/// Adds or edits one Zellij action. Renaming updates every button and gesture that uses it.
private struct ZellijActionSheet: View {
    let configuration: Configuration
    /// `nil` = new.
    let originalName: String?
    let onDone: (Configuration) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var draft: ActionDraft
    @State private var issues: [ConfigIssue] = []

    init(configuration: Configuration, name: String?, onDone: @escaping (Configuration) -> Void) {
        self.configuration = configuration
        originalName = name
        self.onDone = onDone
        _name = State(initialValue: name ?? "")
        _draft = State(initialValue: name.flatMap { configuration.zellijActions[$0] }.map(ActionDraft.init) ?? ActionDraft(kind: .key))
    }

    private var users: [String] { originalName.map(configuration.zellijActionUsers) ?? [] }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name, e.g. tab_next", text: $name)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)
                } header: {
                    Text("Name")
                } footer: {
                    if users.isEmpty {
                        Text("Letters, digits, - and _ only.")
                    } else {
                        Text("Letters, digits, - and _ only. Used by \(users.joined(separator: ", ")); a new name is updated there too.")
                    }
                }
                ActionEditor(draft: $draft, allowedKinds: ActionDraft.Kind.inputOnly)
                ProblemsSection(issues: issues)
            }
            .navigationTitle(originalName == nil ? "New Zellij action" : "Zellij action")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { done() }
                }
            }
        }
    }

    private func done() {
        let newName = name.trimmingCharacters(in: .whitespaces)
        var new = configuration
        var problems: [ConfigIssue] = []
        if !Configuration.isUsableID(newName) {
            problems.append(ConfigIssue(.error, path: "zellij_actions", "“\(newName)” is not a valid name; use letters, digits, - and _ only"))
        } else if newName != originalName, new.zellijActions[newName] != nil {
            problems.append(ConfigIssue(.error, path: "zellij_actions.\(newName)", "there is already an action with this name"))
        } else {
            if let originalName, originalName != newName { new.renameZellijAction(originalName, to: newName) }
            new.zellijActions[newName] = draft.action
            problems = new.blockingErrors
        }
        issues = problems
        guard problems.isEmpty else { return }
        onDone(new)
        dismiss()
    }
}
#endif
