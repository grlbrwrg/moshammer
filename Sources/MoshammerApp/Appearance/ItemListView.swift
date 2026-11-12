#if canImport(UIKit)
import MoshammerConfig
import SwiftUI

/// The list of key bars, gesture maps, themes or terminal menus: open one to edit it; duplicate, rename,
/// export or delete it; add a new one from a preset. Every change is saved at once.
struct ItemListView: View {
    @ObservedObject var app: AppModel
    let kind: Configuration.ItemKind

    private struct Row: Identifiable {
        var id: String
        var name: String
        var detail: String
    }

    private struct Renaming: Identifiable {
        var id: String
    }

    @State private var blocked: Notice?
    @State private var toDelete: Row?
    @State private var renaming: Renaming?
    @State private var renamingID: String?
    @State private var newName = ""
    @State private var export: ExportFile?

    private var title: String {
        switch kind {
        case .keyBar: "Key bars"
        case .gestureMap: "Gesture maps"
        case .theme: "Themes"
        case .menu: "Menus"
        }
    }

    private var rows: [Row] {
        let c = app.configuration
        func used(_ id: String) -> String {
            let count = c.profiles(using: kind, id: id).count
            return count == 0 ? "not used" : count == 1 ? "1 host" : "\(count) hosts"
        }
        switch kind {
        case .keyBar:
            return c.keyBars.map { bar in
                let buttons = bar.pages.reduce(0) { $0 + $1.buttons.count }
                return Row(
                    id: bar.id, name: bar.name,
                    detail: "\(bar.pages.count) \(bar.pages.count == 1 ? "page" : "pages"), \(buttons) keys · \(used(bar.id))")
            }
        case .gestureMap:
            return c.gestureMaps.map { map in
                Row(
                    id: map.id, name: map.name,
                    detail: "\(map.actions.count) of \(MoshammerConfig.Gesture.allCases.count) gestures · \(used(map.id))")
            }
        case .theme:
            return c.themes.map { theme in
                Row(
                    id: theme.id, name: theme.name,
                    detail: "\(FontCatalog.displayName(theme.fontFamily)) \(theme.fontSize.formatted()) pt · \(used(theme.id))")
            }
        case .menu:
            return c.menus.map { menu in
                Row(
                    id: menu.id, name: menu.name,
                    detail: "\(menu.items.count) \(menu.items.count == 1 ? "item" : "items"), button \(menu.buttonPosition.title.lowercased()) · \(used(menu.id))")
            }
        }
    }

    var body: some View {
        List {
            Section {
                ForEach(rows) { row in
                    NavigationLink(value: HomeRoute.appearance(.editor(kind, id: row.id))) {
                        HStack(spacing: 12) {
                            if kind == .theme, let theme = app.configuration.theme(id: row.id) {
                                ThemeSwatch(theme: theme)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(row.name)
                                Text(row.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            delete(row)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        Button {
                            duplicate(row.id)
                        } label: {
                            Label("Duplicate", systemImage: "plus.square.on.square")
                        }
                        .tint(.gray)
                    }
                    .contextMenu {
                        Button {
                            newName = row.name
                            renamingID = row.id
                            renaming = Renaming(id: row.id)
                        } label: {
                            Label("Rename…", systemImage: "pencil")
                        }
                        Button {
                            duplicate(row.id)
                        } label: {
                            Label("Duplicate", systemImage: "plus.square.on.square")
                        }
                        Button {
                            export = ExportFile.make(exportItem(row.id), from: app.configuration)
                        } label: {
                            Label("Export…", systemImage: "square.and.arrow.up")
                        }
                        Button(role: .destructive) {
                            delete(row)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            } footer: {
                Text(
                    "Tap to edit. Swipe left to duplicate or delete; touch and hold to rename or export. Hosts choose their \(kind.noun) in the host editor."
                        + (kind == .menu ? Self.menuFootnote(hasDefault: app.configuration.menu(id: Presets.defaultMenuID) != nil) : "")
                )
            }
        }
        .navigationTitle(title)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    addMenu
                } label: {
                    Label("Add", systemImage: "plus")
                }
            }
        }
        .alert(
            blocked?.title ?? "", isPresented: Binding(get: { blocked != nil }, set: { if !$0 { blocked = nil } }),
            presenting: blocked
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { notice in
            Text(notice.message)
        }
        .confirmationDialog(
            "Delete “\(toDelete?.name ?? "")”?",
            isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }),
            titleVisibility: .visible, presenting: toDelete
        ) { row in
            Button("Delete \(kind.noun)", role: .destructive) {
                var new = app.configuration
                if new.delete(kind, id: row.id) { app.apply(new) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .background {
            // A second alert needs its own view to hang on.
            Color.clear
                .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                    TextField("Name", text: $newName)
                    Button("Rename") { rename() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("The id in config.toml stays the same.")
                }
        }
        .sheet(item: $export, onDismiss: ExportFile.removeAll) { file in
            ActivityView(items: [file.url])
        }
    }

    /// What "the default menu" is: hosts without a menu of their own show the menu with the
    /// id `default`, and the built-in one when there is none (ADR 0018).
    private static func menuFootnote(hasDefault: Bool) -> String {
        hasDefault
            ? "\n\nA host without a menu of its own shows the menu with the id “default”. Delete it to get the built-in menu back."
            : "\n\nA host without a menu of its own shows the built-in menu. To change it, add “Default” from the presets (+): the menu with the id “default” takes its place."
    }

    // MARK: Adding

    @ViewBuilder private var addMenu: some View {
        Section("New from preset") {
            switch kind {
            case .keyBar:
                ForEach(Presets.keyBarPresets) { preset in
                    Button(preset.name) { change { $0.addKeyBar(preset: preset) } }
                }
            case .gestureMap:
                ForEach(Presets.gestureMapPresets) { preset in
                    Button(preset.name) { change { $0.addGestureMap(preset: preset) } }
                }
            case .theme:
                ForEach(Presets.themePresets) { preset in
                    Button(preset.name) { change { $0.addTheme(preset: preset) } }
                }
            case .menu:
                ForEach(Presets.menuPresets) { preset in
                    Button(preset.name) { change { $0.addMenu(preset: preset) } }
                }
            }
        }
        switch kind {
        case .keyBar:
            Button("Empty key bar") {
                change {
                    $0.addKeyBar(preset: KeyBar(id: "keybar", name: "New key bar", pages: [KeyBarPage(name: "Main", buttons: [])]))
                }
            }
        case .gestureMap:
            Button("Empty gesture map") {
                change { $0.addGestureMap(preset: GestureMap(id: "gestures", name: "New gesture map", actions: [:])) }
            }
        case .theme:
            EmptyView()
        case .menu:
            Button("Short menu") {
                change {
                    $0.addMenu(preset: TerminalMenu(
                        id: "menu", name: "New menu",
                        items: [.builtin(.sessions), .builtin(.hosts), .divider, .builtin(.closeSession)]))
                }
            }
        }
    }

    // MARK: Changes

    private func change(_ body: (inout Configuration) -> Void) {
        var new = app.configuration
        body(&new)
        app.apply(new)
    }

    private func duplicate(_ id: String) {
        change { $0.duplicate(kind, id: id) }
    }

    private func delete(_ row: Row) {
        if let reason = app.configuration.deleteBlocker(kind, id: row.id) {
            blocked = Notice(title: "“\(row.name)” is in use", message: reason)
        } else {
            toDelete = row
        }
    }

    private func rename() {
        // The alert clears `renaming` when it closes; the id is kept separately.
        guard let id = renamingID else { return }
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        change { config in
            switch kind {
            case .keyBar: if let i = config.keyBars.firstIndex(where: { $0.id == id }) { config.keyBars[i].name = name }
            case .gestureMap:
                if let i = config.gestureMaps.firstIndex(where: { $0.id == id }) { config.gestureMaps[i].name = name }
            case .theme: if let i = config.themes.firstIndex(where: { $0.id == id }) { config.themes[i].name = name }
            case .menu: if let i = config.menus.firstIndex(where: { $0.id == id }) { config.menus[i].name = name }
            }
        }
    }

    private func exportItem(_ id: String) -> ExportItem {
        switch kind {
        case .keyBar: .keyBar(id)
        case .gestureMap: .gestureMap(id)
        case .theme: .theme(id)
        case .menu: .menu(id)
        }
    }
}

/// A theme at a glance: its background with the foreground and four palette colours.
struct ThemeSwatch: View {
    let theme: Theme

    private func color(_ hex: String) -> Color {
        guard let rgb = RGBColor(hex: hex) else { return .gray }
        return Color(.sRGB, red: Double(rgb.red) / 255, green: Double(rgb.green) / 255, blue: Double(rgb.blue) / 255)
    }

    var body: some View {
        HStack(spacing: 2) {
            Text("Aa")
                .font(.caption.monospaced().weight(.semibold))
                .foregroundStyle(color(theme.foreground))
            ForEach([1, 2, 4, 5], id: \.self) { index in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(color(theme.palette.indices.contains(index) ? theme.palette[index] : ""))
                    .frame(width: 5, height: 14)
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 30)
        .background(color(theme.background), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
        .accessibilityHidden(true)
    }
}
#endif
