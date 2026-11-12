#if canImport(UIKit)
import MoshammerConfig
import SessionKit
import SwiftUI

/// The rows of a terminal menu (ADR 0018), from the entries `TerminalMenuModel` resolved for
/// the session's state. Works inside a `Menu` (the ⋯ button) and inside a `List` (the sheet
/// that an `open_menu` key or gesture shows): groups are sections in both.
struct TerminalMenuItems: View {
    let entries: [TerminalMenuEntry]
    /// In a list a submenu is a disclosure group; in a menu it is a nested menu.
    var inList = false
    /// Rows only, with divider lines instead of sections (inside a disclosure group).
    var flat = false
    let perform: (TerminalMenuCommand) -> Void

    var body: some View {
        if flat {
            ForEach(entries) { entry in
                if entry.isDivider { Divider() } else { row(entry) }
            }
        } else {
            ForEach(Array(TerminalMenuEntry.sections(entries).enumerated()), id: \.offset) { _, section in
                Section {
                    ForEach(section) { row($0) }
                }
            }
        }
    }

    @ViewBuilder private func row(_ entry: TerminalMenuEntry) -> some View {
        switch entry.kind {
        case .button(let command):
            Button(role: entry.isDestructive ? .destructive : nil) {
                perform(command)
            } label: {
                TerminalMenuLabel(title: entry.title, symbol: entry.symbol)
            }
            .disabled(!entry.isEnabled)
            .accessibilityLabel(entry.accessibilityLabel ?? entry.title)
        case .toggle(let command, let isOn):
            Toggle(entry.title, isOn: Binding(get: { isOn }, set: { _ in perform(command) }))
        case .scrollPicker(let options, let selected):
            Picker(entry.title, selection: Binding(get: { selected }, set: { perform(.selectScroll($0)) })) {
                ForEach(options, id: \.self) { Text($0.title).tag($0) }
            }
        case .submenu(let children):
            if inList {
                DisclosureGroup {
                    TerminalMenuItems(entries: children, inList: true, flat: true, perform: perform)
                } label: {
                    TerminalMenuLabel(title: entry.title, symbol: entry.symbol)
                }
            } else {
                Menu {
                    TerminalMenuItems(entries: children, perform: perform)
                } label: {
                    TerminalMenuLabel(title: entry.title, symbol: entry.symbol)
                }
            }
        case .divider:
            EmptyView()
        }
    }
}

/// An entry's title, with its SF Symbol when this iOS has one of that name. The title is
/// what VoiceOver reads.
struct TerminalMenuLabel: View {
    let title: String
    let symbol: String?

    var body: some View {
        if let symbol = KeyCap.usableSymbol(symbol) {
            Label(title, systemImage: symbol)
        } else {
            Text(title)
        }
    }
}

/// The ⋯ button: the three dots on a blurred disc (`floating`) or on their own (`minimal`).
/// Translucent while idle, fully opaque while its menu is open.
struct TerminalMenuButtonLabel: View {
    let button: TerminalMenuButton
    /// Another session has output, rang the bell or waits with a clipboard request.
    var hasBadge = false
    var isOpen = false

    var body: some View {
        Group {
            switch button.style {
            case .floating:
                Image(systemName: "ellipsis")
                    .font(.body.weight(.semibold))
                    .frame(width: 30, height: 30)
                    .background(.ultraThinMaterial, in: Circle())
            case .minimal:
                // No disc, so the row under it stays readable; a shadow keeps the dots
                // visible on any background. The touch area is as large as the disc's.
                Image(systemName: "ellipsis")
                    .font(.footnote.weight(.bold))
                    .shadow(color: .black.opacity(0.7), radius: 1.5)
                    .frame(width: 30, height: 22)
                    .contentShape(Rectangle())
            }
        }
        .overlay(alignment: .topTrailing) {
            if hasBadge {
                Circle().fill(Color.orange).frame(width: 9, height: 9)
            }
        }
        .opacity(isOpen ? 1 : button.opacity)
        .animation(.easeOut(duration: 0.15), value: isOpen)
    }
}

/// The ⋯ button with its menu.
struct TerminalMenuButtonView: View {
    let button: TerminalMenuButton
    let entries: [TerminalMenuEntry]
    var hasBadge = false
    let perform: (TerminalMenuCommand) -> Void

    @State private var isOpen = false

    var body: some View {
        Menu {
            TerminalMenuItems(entries: entries, perform: perform)
                // The menu's content exists while the menu is open.
                .onAppear { isOpen = true }
                .onDisappear { isOpen = false }
        } label: {
            TerminalMenuButtonLabel(button: button, hasBadge: hasBadge, isOpen: isOpen)
                .padding(6)
                .accessibilityLabel(hasBadge ? "Terminal options, activity in another session" : "Terminal options")
        }
        .task(id: isOpen) {
            // Should the menu ever close without telling: back to translucent after a while.
            guard isOpen else { return }
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { isOpen = false }
        }
    }
}

/// The menu as a sheet, for `open_menu` on a key bar button or a gesture: there is no button
/// to open a pop-up menu from (it may be hidden). Same entries, same commands.
struct TerminalMenuSheet: View {
    let entries: [TerminalMenuEntry]
    let perform: (TerminalMenuCommand) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                TerminalMenuItems(entries: entries, inList: true, perform: perform)
            }
            .navigationTitle("Terminal options")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.dark)
    }
}

extension MenuButtonPosition {
    /// Where the button sits in the terminal screen; `nil` when it is hidden.
    var alignment: Alignment? {
        switch self {
        case .topRight: .topTrailing
        case .topLeft: .topLeading
        case .bottomRight: .bottomTrailing
        case .bottomLeft: .bottomLeading
        case .hidden: nil
        }
    }

    var isBottom: Bool { self == .bottomRight || self == .bottomLeft }
}
#endif
