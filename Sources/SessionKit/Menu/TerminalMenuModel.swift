import MoshammerConfig
import TerminalCore

/// A profile's terminal menu (`[[menus]]`, ADR 0018) as the session uses it: its items with
/// runtime actions (`{ zellij = … }` resolved), and the ⋯ button. Pure; the app builds the
/// SwiftUI menu from `entries(for:)`.
public struct TerminalMenuModel: Hashable, Sendable {
    public enum Item: Hashable, Sendable {
        case builtin(MenuBuiltin)
        /// An entry of the user's own. It runs its action through `InputController`, like a
        /// key bar button.
        case action(label: String, symbol: String?, action: TerminalAction)
        case submenu(label: String, symbol: String?, items: [Item])
    }

    public var items: [Item]
    public var button: TerminalMenuButton

    public init(items: [Item] = [], button: TerminalMenuButton = .init()) {
        self.items = items
        self.button = button
    }

    /// Maps a config menu. An entry whose action cannot be mapped is left out (with an
    /// issue); a submenu nested in a submenu is left out too.
    public init(
        menu: TerminalMenu, zellijActions: [String: Action] = [:], path: String = "menus", issues: inout [ConfigIssue]
    ) {
        items = Self.map(menu.items, zellijActions, path: "\(path).items", nested: false, issues: &issues)
        button = TerminalMenuButton(
            position: menu.buttonPosition,
            opacity: min(max(menu.buttonOpacity, TerminalMenu.buttonOpacityRange.lowerBound),
                         TerminalMenu.buttonOpacityRange.upperBound),
            style: menu.buttonStyle)
    }

    private static func map(
        _ items: [MenuItem], _ zellij: [String: Action], path: String, nested: Bool, issues: inout [ConfigIssue]
    ) -> [Item] {
        var out: [Item] = []
        for (index, item) in items.enumerated() {
            let itemPath = "\(path)[\(index)]"
            switch item.kind {
            case .builtin(let builtin):
                out.append(.builtin(builtin))
            case .action(let label, let symbol, let action):
                switch action.kind {
                case .dpad, .modifier, .openMenu:
                    issues.append(ConfigIssue(.error, path: "\(itemPath).action", "cannot be used in a menu"))
                    continue
                default: break
                }
                guard let runtime = ActionMapping.terminalAction(
                    for: action, zellijActions: zellij, path: "\(itemPath).action", issues: &issues)
                else { continue }
                out.append(.action(label: label.isEmpty ? "?" : label, symbol: usable(symbol), action: runtime))
            case .submenu(let label, let symbol, let children):
                guard !nested else {
                    issues.append(ConfigIssue(.error, path: itemPath, "a submenu cannot contain another submenu"))
                    continue
                }
                out.append(.submenu(
                    label: label.isEmpty ? "?" : label, symbol: usable(symbol),
                    items: map(children, zellij, path: "\(itemPath).items", nested: true, issues: &issues)))
            }
        }
        return out
    }

    private static func usable(_ symbol: String?) -> String? {
        symbol.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// The ⋯ button of the terminal screen.
public struct TerminalMenuButton: Hashable, Sendable {
    public var position: MenuButtonPosition
    /// Opacity while idle; the button is fully opaque while the menu is open.
    public var opacity: Double
    public var style: MenuButtonStyle

    public init(position: MenuButtonPosition = .topRight, opacity: Double = TerminalMenu.defaultButtonOpacity,
                style: MenuButtonStyle = .floating) {
        self.position = position
        self.opacity = opacity
        self.style = style
    }

    /// The button as it is shown. A hidden button needs another way to open the menu (an
    /// `open_menu` key or gesture); without one it is shown at the top right, so that nobody
    /// can lock themselves out of the menu.
    public func shown(menuOpensWithoutButton: Bool) -> TerminalMenuButton {
        guard position == .hidden, !menuOpensWithoutButton else { return self }
        var copy = self
        copy.position = .topRight
        return copy
    }

    public var isHidden: Bool { position == .hidden }
}

extension TerminalAction {
    /// The action opens the terminal menu, by itself or as a step of a sequence.
    public var opensMenu: Bool {
        switch self {
        case .openMenu: true
        case .sequence(let steps, _): steps.contains(where: \.opensMenu)
        default: false
        }
    }
}

/// How a vertical drag scrolls in one session: what the menu's scroll picker offers.
public enum TerminalMenuScrollOption: String, Hashable, Sendable, CaseIterable {
    case wheel
    /// The profile's `up`/`down` scroll keys (offered only when it has them).
    case keys
    case scrollback

    public var title: String {
        switch self {
        case .wheel: "Wheel events (Zellij)"
        case .keys: "Scroll keys (profile)"
        case .scrollback: "Local scrollback"
        }
    }
}

/// What the menu needs to know about the session on screen to decide which items show.
public struct TerminalMenuState: Equatable, Sendable {
    public struct OtherSession: Equatable, Sendable {
        public var id: SessionID
        public var name: String
        /// "Connected", "Reconnecting…": for VoiceOver.
        public var stateLabel: String
        /// The session has output, rang the bell or waits with a clipboard request.
        public var hasBadge: Bool

        public init(id: SessionID, name: String, stateLabel: String, hasBadge: Bool = false) {
            self.id = id
            self.name = name
            self.stateLabel = stateLabel
            self.hasBadge = hasBadge
        }
    }

    /// The session's connection is up.
    public var isConnected: Bool
    /// A Mosh profile that runs over the SSH fallback (ADR 0011).
    public var runsOverMoshFallback: Bool
    /// The other live sessions, in switcher order.
    public var otherSessions: [OtherSession]
    public var showsHUD: Bool
    public var scroll: TerminalMenuScrollOption
    /// The profile has usable scroll keys, so the picker offers them.
    public var hasScrollKeys: Bool
    /// "13 pt": the session's text size.
    public var fontSizeLabel: String
    /// The name of the session's theme when the session's text size is its own (after a pinch
    /// or larger/smaller text) and can be saved to it; otherwise `nil`.
    public var themeNameForOwnFontSize: String?
    /// The on-screen keyboard is up.
    public var keyboardShown: Bool
    /// Config sync with a host is switched on (ADR 0017).
    public var syncConfigured: Bool

    public init(
        isConnected: Bool = true, runsOverMoshFallback: Bool = false, otherSessions: [OtherSession] = [],
        showsHUD: Bool = false, scroll: TerminalMenuScrollOption = .wheel, hasScrollKeys: Bool = false,
        fontSizeLabel: String = "13 pt", themeNameForOwnFontSize: String? = nil, keyboardShown: Bool = false,
        syncConfigured: Bool = false
    ) {
        self.isConnected = isConnected
        self.runsOverMoshFallback = runsOverMoshFallback
        self.otherSessions = otherSessions
        self.showsHUD = showsHUD
        self.scroll = scroll
        self.hasScrollKeys = hasScrollKeys
        self.fontSizeLabel = fontSizeLabel
        self.themeNameForOwnFontSize = themeNameForOwnFontSize
        self.keyboardShown = keyboardShown
        self.syncConfigured = syncConfigured
    }
}

/// What activating a menu entry does.
public enum TerminalMenuCommand: Hashable, Sendable {
    /// One of the app's own functions. Never `sessionList`, `scrollMode` or `divider`:
    /// those become `switchSession` entries, a picker and separators.
    case builtin(MenuBuiltin)
    case switchSession(SessionID)
    case selectScroll(TerminalMenuScrollOption)
    /// A custom entry: performed through the session's `InputController`.
    case action(TerminalAction)
}

/// One row of the menu as it is shown right now.
public struct TerminalMenuEntry: Equatable, Sendable, Identifiable {
    public enum Kind: Equatable, Sendable {
        case button(TerminalMenuCommand)
        /// A switch (the debug HUD); activating it runs the command.
        case toggle(TerminalMenuCommand, isOn: Bool)
        /// The scroll picker: one of `options` is `selected`.
        case scrollPicker(options: [TerminalMenuScrollOption], selected: TerminalMenuScrollOption)
        case submenu([TerminalMenuEntry])
        case divider
    }

    /// Stable within one menu: the item's position (`3`, `8.1`), plus the session for a
    /// session entry.
    public var id: String
    public var title: String
    public var symbol: String?
    public var isDestructive: Bool
    public var isEnabled: Bool
    /// Spoken instead of the title, where the title is not enough.
    public var accessibilityLabel: String?
    public var kind: Kind

    public init(id: String, title: String, symbol: String? = nil, isDestructive: Bool = false, isEnabled: Bool = true,
                accessibilityLabel: String? = nil, kind: Kind) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.isDestructive = isDestructive
        self.isEnabled = isEnabled
        self.accessibilityLabel = accessibilityLabel
        self.kind = kind
    }

    public var isDivider: Bool { kind == .divider }

    /// The entries as groups: split at the dividers. Each group is one section of the menu.
    public static func sections(_ entries: [TerminalMenuEntry]) -> [[TerminalMenuEntry]] {
        entries.split(whereSeparator: \.isDivider).map(Array.init)
    }
}

extension TerminalMenuModel {
    /// The menu for the session's current state: every item that applies, in the configured
    /// order. Built-ins follow their own rules (`MenuBuiltin.availability`); a divider shows
    /// only between two groups that both have something; a submenu without visible items is
    /// left out.
    public func entries(for state: TerminalMenuState) -> [TerminalMenuEntry] {
        Self.resolve(items, state: state, prefix: "")
    }

    private static func resolve(_ items: [Item], state: TerminalMenuState, prefix: String) -> [TerminalMenuEntry] {
        var out: [TerminalMenuEntry] = []
        for (index, item) in items.enumerated() {
            let id = "\(prefix)\(index)"
            switch item {
            case .builtin(let builtin):
                out += entries(for: builtin, id: id, state: state)
            case .action(let label, let symbol, let action):
                out.append(TerminalMenuEntry(
                    id: id, title: label, symbol: symbol, isEnabled: state.isConnected || !sendsInput(action),
                    kind: .button(.action(action))))
            case .submenu(let label, let symbol, let children):
                let resolved = resolve(children, state: state, prefix: "\(id).")
                if !resolved.isEmpty {
                    out.append(TerminalMenuEntry(id: id, title: label, symbol: symbol, kind: .submenu(resolved)))
                }
            }
        }
        return normalisingDividers(out)
    }

    /// No divider at the start or the end, and never two in a row.
    private static func normalisingDividers(_ entries: [TerminalMenuEntry]) -> [TerminalMenuEntry] {
        var out: [TerminalMenuEntry] = []
        for entry in entries {
            if entry.isDivider, out.isEmpty || out.last?.isDivider == true { continue }
            out.append(entry)
        }
        while out.last?.isDivider == true { out.removeLast() }
        return out
    }

    /// The action writes to the remote program, which needs a connection. Session and voice
    /// actions work without one.
    static func sendsInput(_ action: TerminalAction) -> Bool {
        switch action {
        case .key, .text, .paste: true
        case .sequence(let steps, _): steps.contains(where: sendsInput)
        case .modifier, .voice, .voiceLanguageToggle, .switchSession, .openSessionPicker, .openMenu: false
        }
    }

    private static func entries(for builtin: MenuBuiltin, id: String, state: TerminalMenuState) -> [TerminalMenuEntry] {
        func button(_ title: String, _ symbol: String? = nil, destructive: Bool = false, enabled: Bool = true)
            -> [TerminalMenuEntry]
        {
            [TerminalMenuEntry(
                id: id, title: title, symbol: symbol, isDestructive: destructive, isEnabled: enabled,
                kind: .button(.builtin(builtin)))]
        }
        switch builtin {
        case .sessions:
            return button("Sessions…", "rectangle.stack")
        case .sessionList:
            // Quick switch without the sheet. The dot is the activity badge.
            return state.otherSessions.map { other in
                TerminalMenuEntry(
                    id: "\(id).\(other.id)", title: other.name + (other.hasBadge ? " •" : ""),
                    symbol: "arrow.right.circle",
                    accessibilityLabel: "Switch to \(other.name), \(other.stateLabel)"
                        + (other.hasBadge ? ", new activity" : ""),
                    kind: .button(.switchSession(other.id)))
            }
        case .hosts:
            return button("Hosts", "house")
        case .selectText:
            return button("Select text", "selection.pin.in.out")
        case .debugHUD:
            return [TerminalMenuEntry(id: id, title: "Debug HUD", kind: .toggle(.builtin(.debugHUD), isOn: state.showsHUD))]
        case .scrollMode:
            let options = TerminalMenuScrollOption.allCases.filter { $0 != .keys || state.hasScrollKeys }
            return [TerminalMenuEntry(id: id, title: "Scroll", kind: .scrollPicker(options: options, selected: state.scroll))]
        case .appearance:
            return button("Appearance…", "paintpalette")
        case .textLarger:
            return button("Larger text (\(state.fontSizeLabel))")
        case .textSmaller:
            return button("Smaller text")
        case .saveSizeToTheme:
            guard let theme = state.themeNameForOwnFontSize else { return [] }
            return button("Save size to theme “\(theme)”")
        case .reconnect:
            return state.isConnected ? [] : button("Reconnect now")
        case .retryMosh:
            return state.runsOverMoshFallback ? button("Retry Mosh") : []
        case .closeSession:
            return button("Close session", destructive: true)
        case .keyboardToggle:
            return state.keyboardShown
                ? button("Hide keyboard", "keyboard.chevron.compact.down") : button("Show keyboard", "keyboard")
        case .paste:
            return button("Paste", "doc.on.clipboard", enabled: state.isConnected)
        case .configSyncCheck:
            return state.syncConfigured ? button("Check config sync", "arrow.triangle.2.circlepath") : []
        case .divider:
            return [TerminalMenuEntry(id: id, title: "", kind: .divider)]
        }
    }
}
