/// A key with modifiers, e.g. Ctrl+T or Alt+↑.
///
/// `key` is a named key (`esc`, `tab`, `enter`, `backspace`, `delete`, `insert`, `home`, `end`,
/// `page_up`, `page_down`, `up`, `down`, `left`, `right`, `space`, `f1`…`f12`) or exactly one
/// character (`"t"`, `":"`, `"/"`).
public struct KeyChord: Sendable, Equatable {
    public var key: String
    public var ctrl: Bool
    public var alt: Bool
    public var shift: Bool

    public init(_ key: String, ctrl: Bool = false, alt: Bool = false, shift: Bool = false) {
        self.key = key
        self.ctrl = ctrl
        self.alt = alt
        self.shift = shift
    }

    public static let namedKeys: [String] =
        ["esc", "tab", "enter", "backspace", "delete", "insert", "home", "end", "page_up", "page_down",
         "up", "down", "left", "right", "space"] + (1...12).map { "f\($0)" }

    /// True for a named key or a single character.
    public var isValidKey: Bool {
        Self.namedKeys.contains(key) || key.count == 1
    }
}

public enum SessionTarget: Sendable, Equatable {
    case next
    case previous
    /// 1-based position in the session switcher.
    case index(Int)
}

/// A serialisable input action, shared by key bar buttons, gestures, scroll keys and
/// `[zellij_actions]`. It mirrors the action model in PLAN M3; `SessionKit.ActionMapping` maps it
/// onto `TerminalCore`'s runtime action type.
///
/// TOML forms (see docs/config.md):
/// - `"paste"`, `"voice"`, `"voice_language_toggle"`, `"open_session_picker"`, `"open_menu"`
/// - `"dpad"`: the arrow pad; only as the action of a key bar button
/// - `{ key = "c", ctrl = true }` (also `alt`, `shift`)
/// - `{ text = "/clear", enter = true }`
/// - `{ sequence = [ … ], delay_ms = 20 }`, or just `[ … ]` without a delay
/// - `{ modifier = "ctrl" }` (sticky Ctrl/Alt)
/// - `{ switch_session = "next" }`, `"prev"`, or a 1-based index
/// - `{ zellij = "tab_next" }`, resolved through `[zellij_actions]`
public struct Action: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case key(KeyChord)
        case text(String, enter: Bool)
        case sequence([Action], delayMs: Int)
        case modifier(StickyModifier)
        case paste
        case voice
        case voiceLanguageToggle
        case switchSession(SessionTarget)
        case openSessionPicker
        /// Opens the terminal's menu (`[[menus]]`), for a menu whose ⋯ button is hidden. Valid
        /// on key bar buttons and gestures; not inside a menu.
        case openMenu
        case zellij(String)
        /// The arrow pad: a key bar button that shows the four arrow keys in a small pad above
        /// the bar. Not an input by itself, so it is valid only as a key bar button's action.
        case dpad
    }

    public var kind: Kind
    /// Unknown keys from the action's inline table, kept on save.
    public var extra: TOMLTable

    public init(_ kind: Kind, extra: TOMLTable = [:]) {
        self.kind = kind
        self.extra = extra
    }

    public static func key(_ key: String, ctrl: Bool = false, alt: Bool = false, shift: Bool = false) -> Action {
        Action(.key(KeyChord(key, ctrl: ctrl, alt: alt, shift: shift)))
    }

    public static func text(_ text: String, enter: Bool = false) -> Action { Action(.text(text, enter: enter)) }
    public static func sequence(_ steps: [Action], delayMs: Int = 0) -> Action { Action(.sequence(steps, delayMs: delayMs)) }
    public static func modifier(_ m: StickyModifier) -> Action { Action(.modifier(m)) }
    public static func switchSession(_ t: SessionTarget) -> Action { Action(.switchSession(t)) }
    public static func zellij(_ name: String) -> Action { Action(.zellij(name)) }
    public static let paste = Action(.paste)
    public static let voice = Action(.voice)
    public static let voiceLanguageToggle = Action(.voiceLanguageToggle)
    public static let openSessionPicker = Action(.openSessionPicker)
    public static let openMenu = Action(.openMenu)
    public static let dpad = Action(.dpad)

    /// The keys of the arrow pad (`"dpad"`), as config key names, in the order up, left, down, right.
    public static let dpadKeys = ["up", "left", "down", "right"]

    /// Stands in for an action that failed to decode, so that array indices in validation paths
    /// stay aligned with the file. Never returned to callers: a decode error fails the load.
    static let placeholder = Action.key("a")

    /// The actions written as bare strings.
    static let unitNames: [(String, Kind)] = [
        ("paste", .paste), ("voice", .voice), ("voice_language_toggle", .voiceLanguageToggle),
        ("open_session_picker", .openSessionPicker), ("open_menu", .openMenu), ("dpad", .dpad),
    ]

    /// Table keys that select the action kind; exactly one must be present.
    static let discriminators = ["key", "text", "sequence", "modifier", "switch_session", "zellij"]

    /// All actions in this action, depth first (the action itself first).
    public var flattened: [Action] {
        if case .sequence(let steps, _) = kind { return [self] + steps.flatMap(\.flattened) }
        return [self]
    }

    /// Replaces `zellij` references by their definitions in `table`. Unknown names stay as they are.
    public func resolvingZellij(_ table: [String: Action]) -> Action {
        switch kind {
        case .zellij(let name): return table[name] ?? self
        case .sequence(let steps, let delay):
            return Action(.sequence(steps.map { $0.resolvingZellij(table) }, delayMs: delay), extra: extra)
        default: return self
        }
    }

    /// Renames `zellij` references (used by import on name collisions).
    func renamingZellij(_ renames: [String: String]) -> Action {
        switch kind {
        case .zellij(let name): return Action(.zellij(renames[name] ?? name), extra: extra)
        case .sequence(let steps, let delay):
            return Action(.sequence(steps.map { $0.renamingZellij(renames) }, delayMs: delay), extra: extra)
        default: return self
        }
    }
}

// MARK: - TOML

extension Action {
    static func decode(_ value: AnyTOML, path: String, log: IssueLog) -> Action? {
        switch value {
        case .string(let s):
            if let unit = unitNames.first(where: { $0.0 == s }) { return Action(unit.1) }
            log.error(path, "unknown action \"\(s)\"; write one of \(unitNames.map { "\"\($0.0)\"" }.joined(separator: ", ")), or a table such as { key = \"esc\" } or { text = \"/clear\", enter = true }")
            return nil
        case .array(let items):
            return Action(.sequence(decodeSteps(items, path: path, log: log), delayMs: 0))
        case .table(let t):
            let present = discriminators.filter { t[$0] != nil }
            guard present.count == 1 else {
                if present.isEmpty {
                    log.error(path, "action needs one of: \(discriminators.joined(separator: ", "))")
                } else {
                    log.error(path, "action has more than one kind (\(present.joined(separator: ", "))); use exactly one")
                }
                return nil
            }
            var r = TableReader(t, path: path, log: log)
            let kind: Kind?
            switch present[0] {
            case "key":
                let key = r.string("key")
                let chord = KeyChord(key ?? "", ctrl: r.bool("ctrl", default: false), alt: r.bool("alt", default: false),
                                     shift: r.bool("shift", default: false))
                kind = key == nil ? nil : .key(chord)
            case "text":
                let text = r.string("text")
                let enter = r.bool("enter", default: false)
                kind = text.map { .text($0, enter: enter) }
            case "sequence":
                let items = r.array("sequence") ?? []
                kind = .sequence(decodeSteps(items, path: r.at("sequence"), log: log), delayMs: r.int("delay_ms", default: 0))
            case "modifier":
                let m = r.enumValue("modifier", default: StickyModifier.ctrl)
                kind = .modifier(m)
            case "switch_session":
                switch r.raw("switch_session") {
                case .string("next"): kind = .switchSession(.next)
                case .string("prev"): kind = .switchSession(.previous)
                case .integer(let i): kind = .switchSession(.index(Int(clamping: i)))
                default:
                    log.error(r.at("switch_session"), "must be \"next\", \"prev\" or a session number (1, 2, …)")
                    kind = nil
                }
            default:  // zellij
                kind = r.string("zellij").map { .zellij($0) }
            }
            let extra = r.extra()
            return kind.map { Action($0, extra: extra) }
        default:
            log.error(path, "must be an action (a string such as \"paste\" or a table such as { key = \"esc\" }), found \(value.typeName)")
            return nil
        }
    }

    private static func decodeSteps(_ items: [AnyTOML], path: String, log: IssueLog) -> [Action] {
        items.enumerated().map { i, v in decode(v, path: Path.index(path, i), log: log) ?? .placeholder }
    }

    func toTOML() -> AnyTOML {
        var t: TOMLTable = [:]
        switch kind {
        case .key(let c):
            t["key"] = .string(c.key)
            if c.ctrl { t["ctrl"] = .boolean(true) }
            if c.alt { t["alt"] = .boolean(true) }
            if c.shift { t["shift"] = .boolean(true) }
        case .text(let s, let enter):
            t["text"] = .string(s)
            if enter { t["enter"] = .boolean(true) }
        case .sequence(let steps, let delay):
            let arr = AnyTOML.array(steps.map { $0.toTOML() })
            if delay == 0 && extra.isEmpty { return arr }
            t["sequence"] = arr
            if delay != 0 { t["delay_ms"] = .integer(Int64(delay)) }
        case .modifier(let m):
            t["modifier"] = .string(m.rawValue)
        case .switchSession(let target):
            switch target {
            case .next: t["switch_session"] = .string("next")
            case .previous: t["switch_session"] = .string("prev")
            case .index(let i): t["switch_session"] = .integer(Int64(i))
            }
        case .zellij(let name):
            t["zellij"] = .string(name)
        case .paste, .voice, .voiceLanguageToggle, .openSessionPicker, .openMenu, .dpad:
            let name = Self.unitNames.first { $0.1 == kind }!.0
            // A unit action with unknown keys cannot be a bare string; there is no table form for
            // it in v1, so such keys cannot exist. Always write the string.
            return .string(name)
        }
        return .table(extra.merging(known: t))
    }
}
