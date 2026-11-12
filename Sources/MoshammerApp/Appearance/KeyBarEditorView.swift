#if canImport(UIKit)
import MoshammerConfig
import SwiftUI

/// Edits one key bar: its pages and their buttons, with the real key bar on top as a live
/// preview. "Save" validates the whole config and writes `config.toml`.
struct KeyBarEditorView: View {
    @ObservedObject var app: AppModel
    let keyBarID: String

    private struct ButtonRef: Identifiable {
        var page: Int
        /// `nil` = a new button for `page`.
        var index: Int?
        var id: String { "\(page)/\(index.map(String.init) ?? "new")" }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var draft = KeyBar(id: "", name: "", pages: [])
    @State private var original: KeyBar?
    @State private var loaded = false
    @State private var issues: [ConfigIssue] = []
    @State private var editing: ButtonRef?
    @State private var export: ExportFile?

    private var zellijNames: [String] { app.configuration.zellijActions.keys.sorted() }

    private var barPath: String {
        "keybars[\(app.configuration.keyBars.firstIndex { $0.id == keyBarID } ?? 0)]"
    }

    var body: some View {
        Group {
            if loaded, original == nil {
                MissingItemView(noun: "key bar")
            } else {
                form
            }
        }
        .navigationTitle(draft.name.isEmpty ? "Key bar" : draft.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                EditButton()
                Button("Save") { save() }
                    .disabled(original == nil || draft == original)
            }
        }
        .unsavedChangesGuard(original != nil && draft != original)
        .onAppear { load() }
        .sheet(item: $editing) { ref in
            ButtonEditorSheet(
                button: button(ref), isNew: ref.index == nil, zellijNames: zellijNames,
                onDone: { set($0, at: ref) }, onDelete: ref.index == nil ? nil : { remove(ref) })
        }
        .sheet(item: $export, onDismiss: ExportFile.removeAll) { ActivityView(items: [$0.url]) }
    }

    private var form: some View {
        Form {
            Section {
                KeyBarPreview(keyBar: draft, zellijActions: app.configuration.zellijActions)
                    .frame(height: KeyBarPreview.height)
                    .listRowInsets(EdgeInsets())
            } header: {
                Text("Preview")
            } footer: {
                Text("As in the terminal. With several pages, the button at the right switches pages. A page that is too wide scrolls sideways.")
            }

            Section {
                TextField("Name", text: $draft.name)
                LabeledContent("Id") { Text(draft.id).font(.body.monospaced()) }
            }

            ForEach(Array(draft.pages.enumerated()), id: \.offset) { index, page in
                pageSection(index, page)
            }

            Section {
                Button {
                    draft.addPage()
                } label: {
                    Label("Add page", systemImage: "plus.rectangle.on.rectangle")
                }
                Button {
                    export = ExportFile.make(.keyBar(keyBarID), from: app.configuration)
                } label: {
                    Label("Export saved version…", systemImage: "square.and.arrow.up")
                }
            }

            ProblemsSection(issues: issues)
        }
    }

    // MARK: Pages

    private func pageName(_ index: Int) -> Binding<String> {
        Binding(
            get: { draft.pages.indices.contains(index) ? draft.pages[index].name ?? "" : "" },
            set: { name in
                guard draft.pages.indices.contains(index) else { return }
                draft.pages[index].name = name.isEmpty ? nil : name
            })
    }

    @ViewBuilder private func pageSection(_ index: Int, _ page: KeyBarPage) -> some View {
        Section {
            TextField("Page name (optional)", text: pageName(index))
            ForEach(Array(page.buttons.enumerated()), id: \.offset) { buttonIndex, button in
                Button {
                    editing = ButtonRef(page: index, index: buttonIndex)
                } label: {
                    ButtonRow(button: button, hasProblem: hasProblem(page: index, button: buttonIndex))
                }
                .buttonStyle(.plain)
                .contextMenu {
                    ForEach(Array(draft.pages.enumerated()), id: \.offset) { target, other in
                        if target != index {
                            Button("Move to \(pageTitle(target, other))") {
                                draft.moveButton(fromPage: index, index: buttonIndex, toPage: target)
                            }
                        }
                    }
                    Button("Delete", role: .destructive) {
                        draft.removeButtons(inPage: index, atOffsets: [buttonIndex])
                    }
                }
            }
            .onMove { draft.moveButtons(inPage: index, fromOffsets: Array($0), toOffset: $1) }
            .onDelete { draft.removeButtons(inPage: index, atOffsets: Array($0)) }
            Button {
                editing = ButtonRef(page: index, index: nil)
            } label: {
                Label("Add button", systemImage: "plus")
            }
        } header: {
            HStack {
                Text(pageTitle(index, page))
                Spacer()
                Menu {
                    Button("Move page up") { draft.movePages(fromOffsets: [index], toOffset: index - 1) }
                        .disabled(index == 0)
                    Button("Move page down") { draft.movePages(fromOffsets: [index], toOffset: index + 2) }
                        .disabled(index == draft.pages.count - 1)
                    Button("Delete page", role: .destructive) { draft.removePage(at: index) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .accessibilityLabel("Page options")
                }
                .textCase(nil)
            }
        } footer: {
            if index == draft.pages.count - 1 {
                Text("Tap a button to edit it. Drag to reorder (touch and hold, or tap Edit for handles); swipe left to delete; touch and hold for moving it to another page.")
            }
        }
    }

    private func pageTitle(_ index: Int, _ page: KeyBarPage) -> String {
        let name = page.name ?? ""
        return name.isEmpty ? "Page \(index + 1)" : "Page \(index + 1): \(name)"
    }

    private func hasProblem(page: Int, button: Int) -> Bool {
        let prefix = "\(barPath).pages[\(page)].buttons[\(button)]"
        return issues.contains { $0.path.hasPrefix(prefix + ".") || $0.path == prefix }
    }

    // MARK: Buttons

    private func button(_ ref: ButtonRef) -> KeyBarButton {
        if let index = ref.index, draft.pages.indices.contains(ref.page),
           draft.pages[ref.page].buttons.indices.contains(index) {
            return draft.pages[ref.page].buttons[index]
        }
        return KeyBarButton("", .key("esc"))
    }

    private func set(_ button: KeyBarButton, at ref: ButtonRef) {
        guard draft.pages.indices.contains(ref.page) else { return }
        if let index = ref.index {
            guard draft.pages[ref.page].buttons.indices.contains(index) else { return }
            draft.pages[ref.page].buttons[index] = button
        } else {
            draft.addButton(button, toPage: ref.page)
        }
    }

    private func remove(_ ref: ButtonRef) {
        if let index = ref.index { draft.removeButtons(inPage: ref.page, atOffsets: [index]) }
    }

    // MARK: Load and save

    private func load() {
        guard !loaded else { return }
        loaded = true
        if let bar = app.configuration.keyBar(id: keyBarID) {
            draft = bar
            original = bar
        }
    }

    private func save() {
        var bar = draft
        bar.name = bar.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if bar.name.isEmpty { bar.name = bar.id }
        var new = app.configuration
        guard let index = new.keyBars.firstIndex(where: { $0.id == keyBarID }) else { return }
        new.keyBars[index] = bar
        issues = new.blockingErrors
        guard issues.isEmpty else { return }
        app.apply(new) { saved in
            if saved {
                original = bar
                draft = bar
                dismiss()
            }
        }
    }
}

/// One button in the editor's list: what the key shows, and what it does.
private struct ButtonRow: View {
    let button: KeyBarButton
    let hasProblem: Bool

    var body: some View {
        HStack(spacing: 10) {
            KeyCap(label: button.label, symbol: button.symbol)
            if hasProblem {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.errorText)
            }
            Spacer(minLength: 8)
            Text(button.action.summary)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .contentShape(Rectangle())
    }
}

/// A key as the bar draws it: the SF Symbol when the name exists on this iOS, else the label.
struct KeyCap: View {
    let label: String
    let symbol: String?

    /// The symbol name, when the device has such a symbol.
    static func usableSymbol(_ name: String?) -> String? {
        guard let name, !name.isEmpty, UIImage(systemName: name) != nil else { return nil }
        return name
    }

    var body: some View {
        Group {
            if let symbol = Self.usableSymbol(symbol) {
                Image(systemName: symbol)
            } else {
                Text(label.isEmpty ? "?" : label)
            }
        }
        .font(.system(size: 15, weight: .medium))
        .padding(.horizontal, 8)
        .frame(minWidth: 34, minHeight: 32)
        .background(Color.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityLabel(label)
    }
}

/// Edits one button: label, optional SF Symbol (with a live preview), and its action.
struct ButtonEditorSheet: View {
    let isNew: Bool
    let zellijNames: [String]
    let onDone: (KeyBarButton) -> Void
    let onDelete: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var button: KeyBarButton
    @State private var symbol: String
    @State private var draft: ActionDraft

    init(
        button: KeyBarButton, isNew: Bool, zellijNames: [String], onDone: @escaping (KeyBarButton) -> Void,
        onDelete: (() -> Void)?
    ) {
        self.isNew = isNew
        self.zellijNames = zellijNames
        self.onDone = onDone
        self.onDelete = onDelete
        _button = State(initialValue: button)
        _symbol = State(initialValue: button.symbol ?? "")
        _draft = State(initialValue: ActionDraft(button.action))
    }

    private var trimmedSymbol: String { symbol.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Label, e.g. Esc or ↑", text: $button.label)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("SF Symbol name (optional), e.g. mic", text: $symbol)
                        .font(.body.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.asciiCapable)
                    LabeledContent("The key shows") {
                        KeyCap(label: button.label, symbol: trimmedSymbol)
                    }
                } header: {
                    Text("Button")
                } footer: {
                    if !trimmedSymbol.isEmpty, KeyCap.usableSymbol(trimmedSymbol) == nil {
                        Text("This iOS has no symbol named “\(trimmedSymbol)”, so the key shows the label.")
                            .foregroundStyle(Color.warningText)
                    } else {
                        Text("Keep labels short: a key is as wide as its label. With a symbol, the label is what VoiceOver reads. Symbol names are those of Apple's SF Symbols, such as arrow.up, doc.on.clipboard or keyboard.chevron.compact.down.")
                    }
                }

                ActionEditor(draft: $draft, allowedKinds: ActionDraft.Kind.keyBarButton, zellijNames: zellijNames)
                    .onChange(of: draft.kind) { _, kind in
                        // The arrow pad has a symbol of its own; offer it with a label for VoiceOver.
                        guard kind == .dpad else { return }
                        if trimmedSymbol.isEmpty { symbol = "dpad" }
                        if button.label.trimmingCharacters(in: .whitespaces).isEmpty { button.label = "Arrows" }
                    }

                if let onDelete {
                    Section {
                        Button("Delete button", role: .destructive) {
                            onDelete()
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle(isNew ? "New button" : "Button")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        var result = button
                        result.label = result.label.trimmingCharacters(in: .whitespaces)
                        if result.label.isEmpty { result.label = draft.action.summary }
                        result.symbol = trimmedSymbol.isEmpty ? nil : trimmedSymbol
                        result.action = draft.action
                        onDone(result)
                        dismiss()
                    }
                }
            }
        }
    }
}
#endif
