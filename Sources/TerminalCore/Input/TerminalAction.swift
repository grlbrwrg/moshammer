/// A sticky modifier on the key bar. Raw values match the config file
/// (`{ modifier = "ctrl" }`), so `StickyModifierKey(rawValue: config.rawValue)`
/// maps the config's `StickyModifier`. The config has no `shift` yet; the
/// runtime supports it for completeness.
public enum StickyModifierKey: String, CaseIterable, Hashable, Sendable {
    case ctrl
    case alt
    case shift

    /// The key modifier this sticky modifier adds.
    public var keyModifier: KeyModifiers {
        switch self {
        case .ctrl: .control
        case .alt: .alt
        case .shift: .shift
        }
    }
}

/// Which live connection to switch to. Mirrors the config's `SessionTarget`.
public enum SessionSwitchTarget: Hashable, Sendable {
    case next
    case previous
    /// 1-based position in the session switcher.
    case index(Int)
}

/// The runtime input action shared by key bar buttons, gestures, scroll keys
/// and shortcuts (PLAN M3). It mirrors the config's `Action`, with Zellij
/// actions already resolved to keys and sequences by the config layer.
///
/// Mapping from `MoshammerConfig.Action.Kind`:
/// - `.key(chord)` → `.key(KeyEvent(named: chord.key, modifiers: …))`
/// - `.text(s, enter:)` → `.text(s, enter:)`
/// - `.sequence(steps, delayMs:)` → `.sequence(steps.map(…), delay: .milliseconds(delayMs))`
/// - `.modifier(m)` → `.modifier(StickyModifierKey(rawValue: m.rawValue)!)`
/// - `.paste`, `.voice`, `.voiceLanguageToggle`, `.openSessionPicker`, `.openMenu` → same name
/// - `.switchSession(.next / .previous / .index(i))` → `.switchSession(same)`
/// - `.zellij(name)` → resolve with `Action.resolvingZellij` first
public indirect enum TerminalAction: Hashable, Sendable {
    /// A key press. Active sticky modifiers are added to the event's own.
    case key(KeyEvent)
    /// Literal text, sent as its UTF-8 bytes exactly as written (control
    /// characters such as `\u{1b}` included), then an Enter key press when
    /// `enter` is true.
    case text(String, enter: Bool)
    /// Steps performed in order, with `delay` between consecutive steps (not
    /// before the first or after the last).
    case sequence([TerminalAction], delay: Duration = .zero)
    /// Taps a sticky modifier (tap = one-shot, double tap = lock, tap while
    /// locked = off).
    case modifier(StickyModifierKey)
    /// Asks the host to read the pasteboard and call `InputController.paste`.
    case paste
    case voice
    case voiceLanguageToggle
    case switchSession(SessionSwitchTarget)
    case openSessionPicker
    /// Opens the terminal's options menu (for a menu whose button is hidden).
    case openMenu
}

extension KeyEvent.Key {
    /// The key for a config key name: one of `esc tab enter backspace delete
    /// insert home end page_up page_down up down left right space f1`…`f25`,
    /// or exactly one character. `nil` for anything else.
    public init?(named name: String) {
        switch name {
        case "esc": self = .escape
        case "tab": self = .tab
        case "enter": self = .enter
        case "backspace": self = .backspace
        case "delete": self = .delete
        case "insert": self = .insert
        case "home": self = .home
        case "end": self = .end
        case "page_up": self = .pageUp
        case "page_down": self = .pageDown
        case "up": self = .arrowUp
        case "down": self = .arrowDown
        case "left": self = .arrowLeft
        case "right": self = .arrowRight
        case "space": self = .character(" ")
        default:
            if name.count == 1, let character = name.first {
                self = .character(character)
            } else if name.count >= 2, name.first == "f", let number = Int(name.dropFirst()), (1...25).contains(number) {
                self = .function(number)
            } else {
                return nil
            }
        }
    }
}

extension KeyEvent {
    /// A key from a config key name (see `KeyEvent.Key(named:)`).
    public init?(named name: String, modifiers: KeyModifiers = []) {
        guard let key = Key(named: name) else { return nil }
        self.init(key, modifiers: modifiers)
    }
}
