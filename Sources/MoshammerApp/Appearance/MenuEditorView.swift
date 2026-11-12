#if canImport(UIKit)
import MoshammerConfig
import SessionKit
import SwiftUI

/// Edits one terminal menu (ADR 0018): its items (built-ins, entries of the user's own,
/// submenus), and where its ⋯ button is. On top a preview with the real button and the real
/// menu. "Save" validates the whole config and writes `config.toml`.
struct MenuEditorView: View {
    @ObservedObject var app: AppModel
    let menuID: String

    /// What the sheet edits or adds.
    private enum Editing: Identifiable {
        /// A custom entry: an existing one, or a new one for the menu (`nil`) or a submenu.
        case entry(MenuItemPath?, submenu: Int?)
        /// The picker of built-in items, adding to the menu (`nil`) or a submenu.
        case builtin(submenu: Int?)

        var id: String {
            switch self {
            case .entry(let path, let submenu):
                "entry/\(path.map { "\($0.index).\($0.child ?? -1)" } ?? "new")/\(submenu ?? -1)"
            case .builtin(let submenu): "builtin/\(submenu ?? -1)"
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var draft = TerminalMenu(id: "", name: "", items: [])
    @State private var original: TerminalMenu?
    @State private var loaded = false
    @State private var issues: [ConfigIssue] = []
    @State private var editing: Editing?
    @State private var export: ExportFile?
    @State private var previewEverything = false
    @State private var previewNote: String?

    private var zellijNames: [String] { app.configuration.zellijActions.keys.sorted() }

    private var menuPath: String {
        "menus[\(app.configuration.menus.firstIndex { $0.id == menuID } ?? 0)]"
    }

    var body: some View {
        Group {
            if loaded, original == nil {
                MissingItemView(noun: "menu")
            } else {
                form
            }
        }
        .navigationTitle(draft.name.isEmpty ? "Menu" : draft.name)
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
        .sheet(item: $editing) { target in
            switch target {
            case .entry(let path, let submenu):
                MenuEntrySheet(
                    item: path.flatMap { draft.item(at: $0) }, zellijNames: zellijNames,
                    onDone: { item in
                        if let path { draft.setItem(item, at: path) } else { draft.addItem(item, to: submenu) }
                    },
                    onDelete: path.map { path in { remove(path) } })
            case .builtin(let submenu):
                MenuBuiltinPicker { draft.addItem(.builtin($0), to: submenu) }
            }
        }
        .sheet(item: $export, onDismiss: ExportFile.removeAll) { ActivityView(items: [$0.url]) }
    }

    private var form: some View {
        Form {
            previewSection
            Section {
                TextField("Name", text: $draft.name)
                LabeledContent("Id") { Text(draft.id).font(.body.monospaced()) }
            }
            buttonSection
            itemsSection(submenu: nil)
            ForEach(draft.submenus, id: \.index) { submenu in
                itemsSection(submenu: submenu.index)
            }
            Section {
                Button {
                    export = ExportFile.make(.menu(menuID), from: app.configuration)
                } label: {
                    Label("Export saved version…", systemImage: "square.and.arrow.up")
                }
            }
            ProblemsSection(issues: issues)
        }
    }

    // MARK: Preview

    /// The draft as a session would show it.
    private var model: TerminalMenuModel {
        var ignored: [ConfigIssue] = []
        return TerminalMenuModel(menu: draft, zellijActions: app.configuration.zellijActions, issues: &ignored)
    }

    /// A connected single session, or one in which every built-in applies.
    private var previewState: TerminalMenuState {
        guard previewEverything else { return TerminalMenuState() }
        return TerminalMenuState(
            isConnected: false, runsOverMoshFallback: true,
            otherSessions: [
                .init(id: SessionID(rawValue: -1), name: "Dev box", stateLabel: "Connected"),
                .init(id: SessionID(rawValue: -2), name: "Pi", stateLabel: "Connected", hasBadge: true),
            ],
            hasScrollKeys: true, themeNameForOwnFontSize: "Dracula", syncConfigured: true)
    }

    private var previewSection: some View {
        Section {
            let button = model.button.shown(menuOpensWithoutButton: false)
            ZStack(alignment: button.position.alignment ?? .topTrailing) {
                // A piece of a terminal with a full first row, to judge how much the button covers.
                VStack(alignment: .leading, spacing: 2) {
                    Text(" 1 main  2 logs  3 build  4 notes  5 deploy  6 misc ")
                        .foregroundStyle(.black)
                        .background(Color.green.opacity(0.85))
                    Text("$ git status")
                    Text("On branch main")
                    Spacer(minLength: 0)
                    Text("$ ")
                }
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(1)
                .foregroundStyle(.white.opacity(0.9))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .accessibilityHidden(true)

                TerminalMenuButtonView(button: button, entries: model.entries(for: previewState)) { command in
                    previewNote = Self.describe(command)
                }
            }
            .frame(height: 110)
            .background(Color.black)
            .environment(\.colorScheme, .dark)
            .listRowInsets(EdgeInsets())

            Toggle("Show the items of every state", isOn: $previewEverything)
        } header: {
            Text("Preview")
        } footer: {
            Text(
                (previewNote.map { "\($0)\n" } ?? "")
                    + "Tap the button: it opens this menu as the terminal would, here without doing anything. Normally the preview shows a connected, single session; items such as Reconnect, Retry Mosh or other sessions appear only when they apply."
                    + (draft.buttonPosition == .hidden ? " The button is hidden in the terminal; it is shown here so that you can try the menu." : ""))
        }
    }

    private static func describe(_ command: TerminalMenuCommand) -> String {
        switch command {
        case .builtin(let builtin): "Chosen: \(builtin.title)."
        case .switchSession: "Chosen: switch to another session."
        case .selectScroll(let option): "Chosen: \(option.title)."
        case .action(let action): "Chosen: \(KeyBarAccessibility.describe(action, visibleLabel: "an entry of yours").label)."
        }
    }

    // MARK: Button

    /// The hosts that show this menu but have no key or gesture that opens it.
    private var hostsWithoutWayIn: [String] {
        let config = app.configuration
        return config.profiles(using: .menu, id: menuID).filter { !config.canOpenMenuWithoutButton($0) }.map(\.name)
    }

    private var buttonSection: some View {
        Section {
            Picker("Position", selection: $draft.buttonPosition) {
                ForEach(MenuButtonPosition.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("Style", selection: $draft.buttonStyle) {
                ForEach(MenuButtonStyle.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            VStack(alignment: .leading) {
                LabeledContent("Opacity", value: "\(Int((draft.buttonOpacity * 100).rounded())) %")
                Slider(value: $draft.buttonOpacity, in: TerminalMenu.buttonOpacityRange, step: 0.05)
                    .accessibilityLabel("Button opacity")
            }
        } header: {
            Text("Button")
        } footer: {
            if draft.buttonPosition == .hidden {
                if hostsWithoutWayIn.isEmpty {
                    Text("Hidden: the menu is opened by a key bar button or a gesture with the action “Open terminal menu”.")
                } else {
                    Text(
                        "Hidden needs another way to open the menu: give the key bar or the gesture map of \(hostsWithoutWayIn.joined(separator: ", ")) the action “Open terminal menu”. Until then the button stays at the top right there, so that the menu cannot get lost."
                    )
                    .foregroundStyle(Color.warningText)
                }
            } else {
                Text("The opacity is for the button at rest; it is fully visible while its menu is open. Minimal shows only the three dots. Buttons at the bottom sit just above the key bar.")
            }
        }
    }

    // MARK: Items

    @ViewBuilder private func itemsSection(submenu: Int?) -> some View {
        let items = draft.items(in: submenu)
        Section {
            if let submenu {
                TextField("Submenu label", text: submenuLabel(submenu))
                TextField("SF Symbol name (optional)", text: submenuSymbol(submenu))
                    .font(.body.monospaced())
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.asciiCapable)
            }
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                let path = submenu.map { MenuItemPath($0, child: index) } ?? MenuItemPath(index)
                row(item, at: path)
            }
            .onMove { draft.moveItems(in: submenu, fromOffsets: Array($0), toOffset: $1) }
            .onDelete { draft.removeItems(in: submenu, atOffsets: Array($0)) }
            Menu {
                Button {
                    editing = .builtin(submenu: submenu)
                } label: {
                    Label("Built-in item…", systemImage: "list.bullet")
                }
                Button {
                    editing = .entry(nil, submenu: submenu)
                } label: {
                    Label("Entry of your own…", systemImage: "terminal")
                }
                if submenu == nil {
                    Button {
                        draft.addSubmenu()
                    } label: {
                        Label("Submenu", systemImage: "folder")
                    }
                }
                Button {
                    draft.addItem(.divider, to: submenu)
                } label: {
                    Label("Divider", systemImage: "minus")
                }
            } label: {
                Label("Add item", systemImage: "plus")
            }
        } header: {
            Text(submenu.map { "Submenu: \(draft.items[$0].label)" } ?? "Items")
        } footer: {
            if submenu == nil {
                Text("Tap an entry of your own to edit it. Drag to reorder (touch and hold, or tap Edit for handles); swipe left to remove; touch and hold to move an item into a submenu. Built-in items show only when they apply. A submenu's items are listed below.")
            }
        }
    }

    @ViewBuilder private func row(_ item: MenuItem, at path: MenuItemPath) -> some View {
        Group {
            if case .action = item.kind {
                Button {
                    editing = .entry(path, submenu: nil)
                } label: {
                    MenuItemRow(item: item, hasProblem: hasProblem(path))
                }
                .buttonStyle(.plain)
            } else {
                MenuItemRow(item: item, hasProblem: hasProblem(path))
            }
        }
        .contextMenu {
            if !item.isSubmenu {
                ForEach(draft.submenus, id: \.index) { target in
                    if path.child == nil || path.index != target.index {
                        Button("Move to submenu “\(target.label)”") { draft.moveItem(at: path, toSubmenu: target.index) }
                    }
                }
                if path.child != nil {
                    Button("Move out of the submenu") { draft.moveItem(at: path, toSubmenu: nil) }
                }
            }
            Button("Remove", role: .destructive) { remove(path) }
        }
    }

    private func remove(_ path: MenuItemPath) {
        if let child = path.child {
            draft.removeItems(in: path.index, atOffsets: [child])
        } else {
            draft.removeItems(atOffsets: [path.index])
        }
    }

    private func submenuLabel(_ index: Int) -> Binding<String> {
        Binding(
            get: { draft.items.indices.contains(index) ? draft.items[index].label : "" },
            set: { label in
                guard draft.items.indices.contains(index), case .submenu(_, let symbol, let items) = draft.items[index].kind
                else { return }
                draft.items[index].kind = .submenu(label: label, symbol: symbol, items: items)
            })
    }

    private func submenuSymbol(_ index: Int) -> Binding<String> {
        Binding(
            get: { draft.items.indices.contains(index) ? draft.items[index].symbol ?? "" : "" },
            set: { symbol in
                guard draft.items.indices.contains(index), case .submenu(let label, _, let items) = draft.items[index].kind
                else { return }
                let trimmed = symbol.trimmingCharacters(in: .whitespaces)
                draft.items[index].kind = .submenu(label: label, symbol: trimmed.isEmpty ? nil : trimmed, items: items)
            })
    }

    private func hasProblem(_ path: MenuItemPath) -> Bool {
        var prefix = "\(menuPath).items[\(path.index)]"
        if let child = path.child { prefix += ".items[\(child)]" }
        return issues.contains { $0.path.hasPrefix(prefix + ".") || $0.path == prefix }
    }

    // MARK: Load and save

    private func load() {
        guard !loaded else { return }
        loaded = true
        if let menu = app.configuration.menu(id: menuID) {
            draft = menu
            original = menu
        }
    }

    private func save() {
        var menu = draft
        menu.name = menu.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if menu.name.isEmpty { menu.name = menu.id }
        var new = app.configuration
        guard let index = new.menus.firstIndex(where: { $0.id == menuID }) else { return }
        new.menus[index] = menu
        issues = new.blockingErrors
        guard issues.isEmpty else { return }
        app.apply(new) { saved in
            if saved {
                original = menu
                draft = menu
                dismiss()
            }
        }
    }
}

/// One item in the editor's list.
private struct MenuItemRow: View {
    let item: MenuItem
    let hasProblem: Bool

    var body: some View {
        HStack(spacing: 10) {
            switch item.kind {
            case .builtin(.divider):
                VStack { Divider() }
                Text("Divider").font(.subheadline).foregroundStyle(.secondary)
                VStack { Divider() }
            case .builtin(let builtin):
                Image(systemName: "gearshape").foregroundStyle(.secondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(builtin.title)
                    Text(builtin.availability == "always" ? "Built-in" : "Built-in · \(builtin.availability)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case .action(let label, let symbol, let action):
                icon(symbol, fallback: "terminal")
                Text(label.isEmpty ? "?" : label)
                Spacer(minLength: 8)
                Text(action.summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            case .submenu(let label, let symbol, let items):
                icon(symbol, fallback: "folder")
                Text(label.isEmpty ? "?" : label)
                Spacer(minLength: 8)
                Text("Submenu · \(items.count == 1 ? "1 item" : "\(items.count) items")")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if hasProblem {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.errorText)
            }
        }
        .contentShape(Rectangle())
    }

    private func icon(_ symbol: String?, fallback: String) -> some View {
        Image(systemName: KeyCap.usableSymbol(symbol) ?? fallback)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }
}

/// Lists every built-in item with what it does and when it shows; a tap adds it.
private struct MenuBuiltinPicker: View {
    let onPick: (MenuBuiltin) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(MenuBuiltin.allCases, id: \.self) { builtin in
                        Button {
                            onPick(builtin)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(builtin.title).foregroundStyle(.primary)
                                Text(builtin.explanation).font(.footnote).foregroundStyle(.secondary)
                                Text("Shown: \(builtin.availability)").font(.caption).foregroundStyle(.secondary)
                                Text(builtin.rawValue).font(.caption.monospaced()).foregroundStyle(.tertiary)
                            }
                        }
                    }
                } footer: {
                    Text("The last line of each is the item's name in config.toml.")
                }
            }
            .navigationTitle("Built-in items")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

/// Edits one entry of the user's own: label, optional SF Symbol, and its action.
private struct MenuEntrySheet: View {
    let isNew: Bool
    let zellijNames: [String]
    let onDone: (MenuItem) -> Void
    let onDelete: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var label: String
    @State private var symbol: String
    @State private var draft: ActionDraft
    private let extra: TOMLTable

    init(item: MenuItem?, zellijNames: [String], onDone: @escaping (MenuItem) -> Void, onDelete: (() -> Void)?) {
        isNew = item == nil
        self.zellijNames = zellijNames
        self.onDone = onDone
        self.onDelete = onDelete
        extra = item?.extra ?? [:]
        if case .action(let label, let symbol, let action) = item?.kind {
            _label = State(initialValue: label)
            _symbol = State(initialValue: symbol ?? "")
            _draft = State(initialValue: ActionDraft(action))
        } else {
            _label = State(initialValue: "")
            _symbol = State(initialValue: "")
            _draft = State(initialValue: ActionDraft(kind: .text))
        }
    }

    private var trimmedSymbol: String { symbol.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Label, e.g. git status", text: $label)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("SF Symbol name (optional), e.g. terminal", text: $symbol)
                        .font(.body.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.asciiCapable)
                    LabeledContent("The menu shows") {
                        TerminalMenuLabel(title: label.isEmpty ? draft.action.summary : label, symbol: trimmedSymbol)
                    }
                } header: {
                    Text("Entry")
                } footer: {
                    if !trimmedSymbol.isEmpty, KeyCap.usableSymbol(trimmedSymbol) == nil {
                        Text("This iOS has no symbol named “\(trimmedSymbol)”, so the entry shows only its label.")
                            .foregroundStyle(Color.warningText)
                    } else {
                        Text("The label is what the menu shows and what VoiceOver reads. Entries that type or send keys are greyed out while the session is not connected.")
                    }
                }

                ActionEditor(draft: $draft, allowedKinds: ActionDraft.Kind.menuEntry, zellijNames: zellijNames)

                if let onDelete {
                    Section {
                        Button("Remove entry", role: .destructive) {
                            onDelete()
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle(isNew ? "New entry" : "Entry")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        var text = label.trimmingCharacters(in: .whitespaces)
                        if text.isEmpty { text = draft.action.summary }
                        onDone(MenuItem(
                            .action(label: text, symbol: trimmedSymbol.isEmpty ? nil : trimmedSymbol, action: draft.action),
                            extra: extra))
                        dismiss()
                    }
                }
            }
        }
    }
}
#endif
