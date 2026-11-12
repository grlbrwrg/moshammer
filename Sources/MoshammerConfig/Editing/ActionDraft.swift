/// An `Action` in the shape the action editor edits: one flat set of fields, of which the
/// chosen `kind` uses a few. `ActionDraft(action).action == action` for every valid action, and
/// unknown keys of the original action survive as long as its kind is not changed.
public struct ActionDraft: Sendable, Equatable {
    public enum Kind: String, CaseIterable, Sendable {
        case key, text, sequence, modifier, paste, voice
        case voiceLanguageToggle, switchSession, openSessionPicker, openMenu, zellij, dpad

        public var title: String {
            switch self {
            case .key: "Key"
            case .text: "Text"
            case .sequence: "Sequence"
            case .modifier: "Sticky modifier"
            case .paste: "Paste"
            case .voice: "Voice input"
            case .voiceLanguageToggle: "Toggle voice language"
            case .switchSession: "Switch session"
            case .openSessionPicker: "Open session picker"
            case .openMenu: "Open terminal menu"
            case .zellij: "Zellij action"
            case .dpad: "Arrow pad (d-pad)"
            }
        }

        /// The kinds `[zellij_actions]` entries may use (they are sent to Zellij as input).
        public static let inputOnly: [Kind] = [.key, .text, .sequence]

        /// The kinds a gesture, a scroll key or a sequence step may use: everything but the
        /// arrow pad, which exists only as a key bar button.
        public static let general: [Kind] = allCases.filter { $0 != .dpad }

        /// The kinds a key bar button may use: all of them.
        public static let keyBarButton: [Kind] = allCases

        /// The kinds an entry of a terminal menu may use: no arrow pad, no sticky modifier and
        /// no "open the menu" (the entry is in it).
        public static let menuEntry: [Kind] = allCases.filter { ![.dpad, .modifier, .openMenu].contains($0) }

        /// What the steps of a sequence may use, for an editor that offers `kinds` itself.
        public static func steps(of kinds: [Kind]) -> [Kind] { kinds.filter { $0 != .dpad } }
    }

    public enum SessionChoice: String, CaseIterable, Sendable {
        case next, previous, index
    }

    public var kind: Kind

    // key
    public var key: String
    public var ctrl: Bool
    public var alt: Bool
    public var shift: Bool
    // text: in the readable form of `TextEscapes` (`\e[A`), as shown in the text field.
    public var text: String
    public var enter: Bool
    // sequence
    public var steps: [ActionDraft]
    public var delayMs: Int
    // modifier
    public var modifier: StickyModifier
    // switch session
    public var sessionChoice: SessionChoice
    public var sessionIndex: Int
    // zellij
    public var zellijName: String

    /// Unknown keys of the action this draft was made from, and the kind they belong to.
    private var extra: TOMLTable
    private var extraKind: Kind?

    /// A new action of `kind` with neutral values.
    public init(kind: Kind = .key) {
        self.kind = kind
        key = "esc"
        ctrl = false
        alt = false
        shift = false
        text = ""
        enter = false
        steps = []
        delayMs = 0
        modifier = .ctrl
        sessionChoice = .next
        sessionIndex = 1
        zellijName = ""
        extra = [:]
        extraKind = nil
    }

    public init(_ action: Action) {
        self.init()
        extra = action.extra
        switch action.kind {
        case .key(let chord):
            kind = .key
            key = chord.key
            ctrl = chord.ctrl
            alt = chord.alt
            shift = chord.shift
        case .text(let raw, let enter):
            kind = .text
            text = TextEscapes.readable(raw)
            self.enter = enter
        case .sequence(let steps, let delay):
            kind = .sequence
            self.steps = steps.map(ActionDraft.init)
            delayMs = delay
        case .modifier(let m):
            kind = .modifier
            modifier = m
        case .paste: kind = .paste
        case .voice: kind = .voice
        case .voiceLanguageToggle: kind = .voiceLanguageToggle
        case .openSessionPicker: kind = .openSessionPicker
        case .openMenu: kind = .openMenu
        case .dpad: kind = .dpad
        case .switchSession(let target):
            kind = .switchSession
            switch target {
            case .next: sessionChoice = .next
            case .previous: sessionChoice = .previous
            case .index(let i):
                sessionChoice = .index
                sessionIndex = i
            }
        case .zellij(let name):
            kind = .zellij
            zellijName = name
        }
        extraKind = kind
    }

    /// The action the draft describes. Not validated: the config's validation reports an empty
    /// text, an unknown key and the like with their paths.
    public var action: Action {
        let kept = extraKind == kind ? extra : [:]
        switch kind {
        case .key: return Action(.key(KeyChord(key, ctrl: ctrl, alt: alt, shift: shift)), extra: kept)
        case .text: return Action(.text(TextEscapes.parse(text), enter: enter), extra: kept)
        case .sequence: return Action(.sequence(steps.map(\.action), delayMs: delayMs), extra: kept)
        case .modifier: return Action(.modifier(modifier), extra: kept)
        case .paste: return .paste
        case .voice: return .voice
        case .voiceLanguageToggle: return .voiceLanguageToggle
        case .openSessionPicker: return .openSessionPicker
        case .openMenu: return .openMenu
        case .dpad: return .dpad
        case .switchSession:
            let target: SessionTarget =
                switch sessionChoice {
                case .next: .next
                case .previous: .previous
                case .index: .index(sessionIndex)
                }
            return Action(.switchSession(target), extra: kept)
        case .zellij: return Action(.zellij(zellijName), extra: kept)
        }
    }

    /// True when the key is one of the named keys (as opposed to a single character).
    public var usesNamedKey: Bool { KeyChord.namedKeys.contains(key) }
}

extension KeyChord {
    /// "Ctrl+Alt+T", "Esc", "Page Up": for lists and summaries.
    public var displayName: String {
        var parts: [String] = []
        if ctrl { parts.append("Ctrl") }
        if alt { parts.append("Alt") }
        if shift { parts.append("Shift") }
        parts.append(Self.keyDisplayName(key))
        return parts.joined(separator: "+")
    }

    /// The name of a key as people read it: `page_up` → "Page Up", `t` → "T", `up` → "↑".
    public static func keyDisplayName(_ key: String) -> String {
        switch key {
        case "esc": return "Esc"
        case "tab": return "Tab"
        case "enter": return "Enter"
        case "backspace": return "Backspace"
        case "delete": return "Delete"
        case "insert": return "Insert"
        case "home": return "Home"
        case "end": return "End"
        case "page_up": return "Page Up"
        case "page_down": return "Page Down"
        case "up": return "↑"
        case "down": return "↓"
        case "left": return "←"
        case "right": return "→"
        case "space": return "Space"
        default:
            if key.count >= 2, key.first == "f", Int(key.dropFirst()) != nil { return "F" + key.dropFirst() }
            if key.count == 1, let scalar = key.unicodeScalars.first, scalar >= "a", scalar <= "z" {
                return String(Character(Unicode.Scalar(scalar.value - 32)!))
            }
            return key
        }
    }
}

extension Action {
    /// One line describing the action, for lists: `Ctrl+T`, `"/clear" ⏎`, `Zellij: tab_next`,
    /// `3 steps: Ctrl+T, H, Ctrl+T`.
    public var summary: String {
        switch kind {
        case .key(let chord): return chord.displayName
        case .text(let text, let enter): return "\"\(TextEscapes.readable(text))\"" + (enter ? " ⏎" : "")
        case .sequence(let steps, let delay):
            let list = steps.map(\.summary).joined(separator: ", ")
            let count = steps.count == 1 ? "1 step" : "\(steps.count) steps"
            return (steps.isEmpty ? "Empty sequence" : "\(count): \(list)") + (delay > 0 ? " (\(delay) ms apart)" : "")
        case .modifier(let m): return "Sticky \(m == .ctrl ? "Ctrl" : "Alt")"
        case .paste: return "Paste"
        case .voice: return "Voice input"
        case .voiceLanguageToggle: return "Toggle voice language"
        case .openSessionPicker: return "Open session picker"
        case .openMenu: return "Open terminal menu"
        case .switchSession(.next): return "Next session"
        case .switchSession(.previous): return "Previous session"
        case .switchSession(.index(let i)): return "Session \(i)"
        case .zellij(let name): return "Zellij: \(name)"
        case .dpad: return "Arrow pad (↑ ← ↓ →)"
        }
    }
}

/// Control characters in action text, shown so that they can be read and typed:
/// ESC as `\e`, newline `\n`, carriage return `\r`, tab `\t`, a backslash as `\\`, any other
/// control character as `\xNN`. `parse(readable(s)) == s` for every string.
public enum TextEscapes {
    public static func readable(_ raw: String) -> String {
        var out = ""
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 0x1B: out += "\\e"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x5C: out += "\\\\"
            case 0x00...0x1F, 0x7F:
                out += "\\x" + hex(scalar.value >> 4) + hex(scalar.value & 0xF)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// The reverse of `readable`. Also accepts `\xNN` for any byte below 0x80. A backslash
    /// that starts no known escape stays as typed.
    public static func parse(_ shown: String) -> String {
        let scalars = Array(shown.unicodeScalars)
        var out = String.UnicodeScalarView()
        var i = 0
        while i < scalars.count {
            let c = scalars[i]
            guard c == "\\", i + 1 < scalars.count else {
                out.append(c)
                i += 1
                continue
            }
            let next = scalars[i + 1]
            switch next {
            case "e": out.append("\u{1B}"); i += 2
            case "n": out.append("\n"); i += 2
            case "r": out.append("\r"); i += 2
            case "t": out.append("\t"); i += 2
            case "\\": out.append("\\"); i += 2
            case "x":
                if i + 3 < scalars.count, let hi = digit(scalars[i + 2]), let lo = digit(scalars[i + 3]),
                   hi < 8, let value = Unicode.Scalar(hi << 4 | lo) {
                    out.append(value)
                    i += 4
                } else {
                    out.append(c)
                    i += 1
                }
            default:
                out.append(c)
                i += 1
            }
        }
        return String(out)
    }

    private static func hex(_ nibble: UInt32) -> String {
        String(Array("0123456789abcdef")[Int(nibble)])
    }

    private static func digit(_ s: Unicode.Scalar) -> UInt32? {
        switch s {
        case "0"..."9": s.value - 48
        case "a"..."f": s.value - 87
        case "A"..."F": s.value - 55
        default: nil
        }
    }
}
