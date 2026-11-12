/// A key bar (`[[keybars]]`): pages of buttons.
public struct KeyBar: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var pages: [KeyBarPage]
    public var extra: TOMLTable

    public init(id: String, name: String, pages: [KeyBarPage], extra: TOMLTable = [:]) {
        self.id = id
        self.name = name
        self.pages = pages
        self.extra = extra
    }

    /// All actions on all buttons, for validation and reference rewriting.
    var allActions: [Action] { pages.flatMap { $0.buttons.map(\.action) } }
}

public struct KeyBarPage: Sendable, Equatable {
    /// Optional page title.
    public var name: String?
    public var buttons: [KeyBarButton]
    public var extra: TOMLTable

    public init(name: String? = nil, buttons: [KeyBarButton], extra: TOMLTable = [:]) {
        self.name = name
        self.buttons = buttons
        self.extra = extra
    }
}

public struct KeyBarButton: Sendable, Equatable {
    /// The button's text. Also its accessibility label when a `symbol` is shown instead.
    public var label: String
    /// Optional SF Symbol name (`symbol = "mic"`), drawn instead of the label. An unknown name
    /// falls back to the label.
    public var symbol: String?
    public var action: Action
    public var extra: TOMLTable

    public init(_ label: String, _ action: Action, symbol: String? = nil, extra: TOMLTable = [:]) {
        self.label = label
        self.symbol = symbol
        self.action = action
        self.extra = extra
    }
}

public enum Gesture: String, ConfigEnum, Hashable {
    case swipeLeft = "swipe_left"
    case swipeRight = "swipe_right"
    case twoFingerSwipeLeft = "two_finger_swipe_left"
    case twoFingerSwipeRight = "two_finger_swipe_right"
    case tap
    case doubleTap = "double_tap"
    case twoFingerTap = "two_finger_tap"
    case longPress = "long_press"
}

/// A gesture map (`[[gesture_maps]]`). Gestures without an action do nothing beyond the app's
/// built-in behaviour (a tap still focuses the terminal).
public struct GestureMap: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var actions: [Gesture: Action]
    public var extra: TOMLTable

    public init(id: String, name: String, actions: [Gesture: Action], extra: TOMLTable = [:]) {
        self.id = id
        self.name = name
        self.actions = actions
        self.extra = extra
    }

    public subscript(gesture: Gesture) -> Action? {
        get { actions[gesture] }
        set { actions[gesture] = newValue }
    }
}

// MARK: - TOML

extension KeyBar {
    static func decode(_ t: TOMLTable, path: String, log: IssueLog) -> KeyBar {
        var r = TableReader(t, path: path, log: log)
        let id = r.requiredString("id", what: "every key bar needs a stable id")
        let name = r.string("name", default: id)
        let pagesPath = r.at("pages")
        let pages = (r.array("pages") ?? []).enumerated().map { i, v -> KeyBarPage in
            let p = Path.index(pagesPath, i)
            if v.tableValue == nil { log.error(p, "must be a table with buttons") }
            return KeyBarPage.decode(v.tableValue ?? [:], path: p, log: log)
        }
        return KeyBar(id: id, name: name, pages: pages, extra: r.extra())
    }

    func toTOML() -> AnyTOML {
        .table(extra.merging(known: ["id": .string(id), "name": .string(name), "pages": .array(pages.map { $0.toTOML() })]))
    }
}

extension KeyBarPage {
    static func decode(_ t: TOMLTable, path: String, log: IssueLog) -> KeyBarPage {
        var r = TableReader(t, path: path, log: log)
        let name = r.string("name")
        let buttonsPath = r.at("buttons")
        let buttons = (r.array("buttons") ?? []).enumerated().map { i, v -> KeyBarButton in
            let p = Path.index(buttonsPath, i)
            if v.tableValue == nil {
                log.error(p, "must be a table such as { label = \"Esc\", action = { key = \"esc\" } }")
            }
            return KeyBarButton.decode(v.tableValue ?? [:], path: p, log: log)
        }
        return KeyBarPage(name: name, buttons: buttons, extra: r.extra())
    }

    func toTOML() -> AnyTOML {
        var t: TOMLTable = ["buttons": .array(buttons.map { $0.toTOML() })]
        if let name { t["name"] = .string(name) }
        return .table(extra.merging(known: t))
    }
}

extension KeyBarButton {
    static func decode(_ t: TOMLTable, path: String, log: IssueLog) -> KeyBarButton {
        var r = TableReader(t, path: path, log: log)
        let label = r.requiredString("label", what: "every button needs a label")
        let action: Action?
        if let raw = r.raw("action") {
            action = Action.decode(raw, path: r.at("action"), log: log)
        } else {
            log.error(r.at("action"), "is missing; every button needs an action")
            action = nil
        }
        let symbol = r.string("symbol")
        let extra = r.extra()
        return KeyBarButton(label, action ?? .placeholder, symbol: symbol, extra: extra)
    }

    func toTOML() -> AnyTOML {
        var t: TOMLTable = ["label": .string(label), "action": action.toTOML()]
        if let symbol { t["symbol"] = .string(symbol) }
        return .table(extra.merging(known: t))
    }
}

extension GestureMap {
    static func decode(_ t: TOMLTable, path: String, log: IssueLog) -> GestureMap {
        var r = TableReader(t, path: path, log: log)
        let id = r.requiredString("id", what: "every gesture map needs a stable id")
        let name = r.string("name", default: id)
        var actions: [Gesture: Action] = [:]
        for g in Gesture.allCases {
            if let raw = r.raw(g.rawValue) {
                actions[g] = Action.decode(raw, path: r.at(g.rawValue), log: log) ?? .placeholder
            }
        }
        return GestureMap(id: id, name: name, actions: actions, extra: r.extra())
    }

    func toTOML() -> AnyTOML {
        var t: TOMLTable = ["id": .string(id), "name": .string(name)]
        for (g, a) in actions { t[g.rawValue] = a.toTOML() }
        return .table(extra.merging(known: t))
    }
}
