/// One thing the terminal's ⋯ menu can do by itself (ADR 0018). The raw value is the name in
/// the config file (`items = ["sessions", "hosts", …]`). Each built-in keeps its own rule
/// for when it shows (`availability`): an item that does not apply right now is left out.
public enum MenuBuiltin: String, ConfigEnum, Hashable {
    case sessions
    case sessionList = "session_list"
    case hosts
    case selectText = "select_text"
    case debugHUD = "debug_hud"
    case scrollMode = "scroll_mode"
    case appearance
    case textLarger = "text_larger"
    case textSmaller = "text_smaller"
    case saveSizeToTheme = "save_size_to_theme"
    case reconnect
    case retryMosh = "retry_mosh"
    case closeSession = "close_session"
    case keyboardToggle = "keyboard_toggle"
    case paste
    case configSyncCheck = "config_sync_check"
    case divider

    /// The name in pickers and lists.
    public var title: String {
        switch self {
        case .sessions: "Sessions…"
        case .sessionList: "Other sessions"
        case .hosts: "Hosts"
        case .selectText: "Select text"
        case .debugHUD: "Debug HUD"
        case .scrollMode: "Scroll mode"
        case .appearance: "Appearance…"
        case .textLarger: "Larger text"
        case .textSmaller: "Smaller text"
        case .saveSizeToTheme: "Save size to theme"
        case .reconnect: "Reconnect now"
        case .retryMosh: "Retry Mosh"
        case .closeSession: "Close session"
        case .keyboardToggle: "Show or hide keyboard"
        case .paste: "Paste"
        case .configSyncCheck: "Check config sync"
        case .divider: "Divider"
        }
    }

    /// One line: what the item does.
    public var explanation: String {
        switch self {
        case .sessions: "Opens the session picker (live sessions, New session)."
        case .sessionList: "One entry per other live session, to switch to it directly."
        case .hosts: "Back to the host list; the sessions stay connected."
        case .selectText: "The next drag selects text."
        case .debugHUD: "Switch for the debug overlay (frame times, grid size)."
        case .scrollMode: "Chooses how a vertical drag scrolls in this session."
        case .appearance: "Opens the editor of the session's theme."
        case .textLarger: "One step larger text in this session."
        case .textSmaller: "One step smaller text in this session."
        case .saveSizeToTheme: "Writes this session's text size to its theme."
        case .reconnect: "Connects again at once."
        case .retryMosh: "Tries Mosh again for a session that fell back to SSH."
        case .closeSession: "Ends this session."
        case .keyboardToggle: "Shows or hides the on-screen keyboard."
        case .paste: "Pastes the clipboard into the terminal."
        case .configSyncCheck: "Fetches and checks the config file on the sync host."
        case .divider: "A separator line between groups of items."
        }
    }

    /// When the item is shown.
    public var availability: String {
        switch self {
        case .sessions, .hosts, .selectText, .debugHUD, .scrollMode, .appearance, .textLarger, .textSmaller,
             .closeSession, .keyboardToggle:
            "always"
        case .sessionList: "one entry per other live session; nothing with a single session"
        case .saveSizeToTheme: "only after the text size of this session was changed (pinch, larger/smaller text)"
        case .reconnect: "only while the session is not connected"
        case .retryMosh: "only while a Mosh host runs over the SSH fallback"
        case .paste: "always; disabled while the session is not connected"
        case .configSyncCheck: "only when config sync with a host is switched on"
        case .divider: "between two groups that both show something"
        }
    }
}

/// Where the ⋯ button sits on the terminal screen.
public enum MenuButtonPosition: String, ConfigEnum {
    case topRight = "top_right"
    case topLeft = "top_left"
    case bottomRight = "bottom_right"
    case bottomLeft = "bottom_left"
    /// No button: the menu is opened by an `"open_menu"` action on a key bar button or a gesture.
    case hidden

    public var title: String {
        switch self {
        case .topRight: "Top right"
        case .topLeft: "Top left"
        case .bottomRight: "Bottom right"
        case .bottomLeft: "Bottom left"
        case .hidden: "Hidden"
        }
    }
}

public enum MenuButtonStyle: String, ConfigEnum {
    /// The round button on a blurred disc.
    case floating
    /// Only the three dots, smaller, without a disc.
    case minimal

    public var title: String {
        switch self {
        case .floating: "Floating"
        case .minimal: "Minimal"
        }
    }
}

/// One entry of a terminal menu.
///
/// TOML forms:
/// - `"sessions"` or `{ builtin = "sessions" }`: a built-in (`MenuBuiltin`);
/// - `{ label = "git status", symbol = "terminal", action = { text = "git status", enter = true } }`:
///   a custom entry that runs an action, like a key bar button;
/// - `{ label = "Zellij", symbol = "square.split.2x1", items = [ … ] }`: a submenu, one level deep.
public struct MenuItem: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case builtin(MenuBuiltin)
        case action(label: String, symbol: String?, action: Action)
        case submenu(label: String, symbol: String?, items: [MenuItem])
    }

    public var kind: Kind
    /// Unknown keys of the item's inline table, kept on save.
    public var extra: TOMLTable

    public init(_ kind: Kind, extra: TOMLTable = [:]) {
        self.kind = kind
        self.extra = extra
    }

    public static func builtin(_ builtin: MenuBuiltin) -> MenuItem { MenuItem(.builtin(builtin)) }
    public static let divider = MenuItem(.builtin(.divider))

    public static func action(_ label: String, _ action: Action, symbol: String? = nil) -> MenuItem {
        MenuItem(.action(label: label, symbol: symbol, action: action))
    }

    public static func submenu(_ label: String, symbol: String? = nil, _ items: [MenuItem]) -> MenuItem {
        MenuItem(.submenu(label: label, symbol: symbol, items: items))
    }

    /// The label of a custom entry or a submenu; a built-in's title.
    public var label: String {
        switch kind {
        case .builtin(let builtin): builtin.title
        case .action(let label, _, _), .submenu(let label, _, _): label
        }
    }

    public var symbol: String? {
        switch kind {
        case .builtin: nil
        case .action(_, let symbol, _), .submenu(_, let symbol, _): symbol
        }
    }

    public var isSubmenu: Bool {
        if case .submenu = kind { return true }
        return false
    }

    /// The items of a submenu; empty for everything else.
    public var children: [MenuItem] {
        if case .submenu(_, _, let items) = kind { return items }
        return []
    }

    /// The actions of this entry and, for a submenu, of its entries.
    var allActions: [Action] {
        switch kind {
        case .builtin: []
        case .action(_, _, let action): [action]
        case .submenu(_, _, let items): items.flatMap(\.allActions)
        }
    }

    /// The item with every custom action replaced by `transform(action)`.
    func mappingActions(_ transform: (Action) -> Action) -> MenuItem {
        switch kind {
        case .builtin: self
        case .action(let label, let symbol, let action):
            MenuItem(.action(label: label, symbol: symbol, action: transform(action)), extra: extra)
        case .submenu(let label, let symbol, let items):
            MenuItem(.submenu(label: label, symbol: symbol, items: items.map { $0.mappingActions(transform) }), extra: extra)
        }
    }

    /// One line for lists: `Sessions…`, `"git status" ⏎`, `3 items`.
    public var summary: String {
        switch kind {
        case .builtin(let builtin): builtin == .divider ? "" : "Built-in"
        case .action(_, _, let action): action.summary
        case .submenu(_, _, let items): items.count == 1 ? "1 item" : "\(items.count) items"
        }
    }

    /// Stands in for an item that failed to decode, so that indices in validation paths stay
    /// aligned with the file. Never returned to callers: a decode error fails the load.
    static let placeholder = MenuItem.divider
}

/// A terminal menu (`[[menus]]`): what the ⋯ button of the terminal screen shows, and where
/// that button is (ADR 0018).
public struct TerminalMenu: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var items: [MenuItem]
    public var buttonPosition: MenuButtonPosition
    /// How opaque the button is while it is not touched; it is fully opaque while the menu is open.
    public var buttonOpacity: Double
    public var buttonStyle: MenuButtonStyle
    public var extra: TOMLTable

    public static let buttonOpacityRange = 0.2...1.0
    /// More translucent than the button used to be (0.65), so that the end of the terminal's
    /// first row (Zellij's tab bar) stays readable under it.
    public static let defaultButtonOpacity = 0.45

    public init(id: String, name: String, items: [MenuItem], buttonPosition: MenuButtonPosition = .topRight,
                buttonOpacity: Double = TerminalMenu.defaultButtonOpacity, buttonStyle: MenuButtonStyle = .floating,
                extra: TOMLTable = [:]) {
        self.id = id
        self.name = name
        self.items = items
        self.buttonPosition = buttonPosition
        self.buttonOpacity = buttonOpacity
        self.buttonStyle = buttonStyle
        self.extra = extra
    }

    /// All actions of all custom entries, for validation and reference rewriting.
    var allActions: [Action] { items.flatMap(\.allActions) }

    mutating func mapActions(_ transform: (Action) -> Action) {
        items = items.map { $0.mappingActions(transform) }
    }
}

// MARK: - TOML

extension MenuItem {
    /// Table keys that select the kind of item; exactly one must be present.
    static let discriminators = ["builtin", "action", "items"]

    static var builtinNames: String { MenuBuiltin.allowedValues.joined(separator: ", ") }

    static func decode(_ value: AnyTOML, path: String, log: IssueLog) -> MenuItem? {
        switch value {
        case .string(let name):
            guard let builtin = MenuBuiltin(rawValue: name) else {
                log.error(path, "unknown menu item \"\(name)\"; the built-in items are: \(builtinNames). For an entry of your own write a table such as { label = \"git status\", action = { text = \"git status\", enter = true } }")
                return nil
            }
            return .builtin(builtin)
        case .table(let t):
            let present = discriminators.filter { t[$0] != nil }
            guard present.count == 1 else {
                if present.isEmpty {
                    log.error(path, "menu item needs one of: builtin (a built-in item), action (an entry of your own, with a label), items (a submenu, with a label)")
                } else {
                    log.error(path, "menu item has more than one kind (\(present.joined(separator: ", "))); use exactly one")
                }
                return nil
            }
            var r = TableReader(t, path: path, log: log)
            let kind: Kind?
            switch present[0] {
            case "builtin":
                if let name = r.string("builtin") {
                    if let builtin = MenuBuiltin(rawValue: name) {
                        kind = .builtin(builtin)
                    } else {
                        log.error(r.at("builtin"), "unknown built-in menu item \"\(name)\"; allowed: \(builtinNames)")
                        kind = nil
                    }
                } else {
                    kind = nil
                }
            case "action":
                let label = r.requiredString("label", what: "every menu entry needs a label")
                let symbol = r.string("symbol")
                let action = r.raw("action").flatMap { Action.decode($0, path: r.at("action"), log: log) }
                kind = .action(label: label, symbol: symbol, action: action ?? .placeholder)
            default:  // items
                let label = r.requiredString("label", what: "every submenu needs a label")
                let symbol = r.string("symbol")
                let itemsPath = r.at("items")
                let items = (r.array("items") ?? []).enumerated().map { i, v in
                    decode(v, path: Path.index(itemsPath, i), log: log) ?? .placeholder
                }
                kind = .submenu(label: label, symbol: symbol, items: items)
            }
            let extra = r.extra()
            return kind.map { MenuItem($0, extra: extra) }
        default:
            log.error(path, "must be a menu item (a string such as \"sessions\" or a table such as { label = \"…\", action = … }), found \(value.typeName)")
            return nil
        }
    }

    func toTOML() -> AnyTOML {
        var t: TOMLTable = [:]
        switch kind {
        case .builtin(let builtin):
            // The short form, unless there are unknown keys to keep.
            if extra.isEmpty { return .string(builtin.rawValue) }
            t["builtin"] = .string(builtin.rawValue)
        case .action(let label, let symbol, let action):
            t["label"] = .string(label)
            if let symbol { t["symbol"] = .string(symbol) }
            t["action"] = action.toTOML()
        case .submenu(let label, let symbol, let items):
            t["label"] = .string(label)
            if let symbol { t["symbol"] = .string(symbol) }
            t["items"] = .array(items.map { $0.toTOML() })
        }
        return .table(extra.merging(known: t))
    }
}

extension TerminalMenu {
    static func decode(_ t: TOMLTable, path: String, log: IssueLog) -> TerminalMenu {
        var r = TableReader(t, path: path, log: log)
        let id = r.requiredString("id", what: "every menu needs a stable id")
        let name = r.string("name", default: id)
        let itemsPath = r.at("items")
        let items = (r.array("items") ?? []).enumerated().map { i, v in
            MenuItem.decode(v, path: Path.index(itemsPath, i), log: log) ?? .placeholder
        }
        return TerminalMenu(
            id: id, name: name, items: items,
            buttonPosition: r.enumValue("button_position", default: .topRight),
            buttonOpacity: r.double("button_opacity", default: TerminalMenu.defaultButtonOpacity),
            buttonStyle: r.enumValue("button_style", default: .floating),
            extra: r.extra())
    }

    func toTOML() -> AnyTOML {
        var t: TOMLTable = ["id": .string(id), "name": .string(name), "items": .array(items.map { $0.toTOML() })]
        // The button's keys are written only when they differ from the defaults.
        if buttonPosition != .topRight { t["button_position"] = .string(buttonPosition.rawValue) }
        if buttonOpacity != TerminalMenu.defaultButtonOpacity { t["button_opacity"] = .float(buttonOpacity) }
        if buttonStyle != .floating { t["button_style"] = .string(buttonStyle.rawValue) }
        return .table(extra.merging(known: t))
    }
}
