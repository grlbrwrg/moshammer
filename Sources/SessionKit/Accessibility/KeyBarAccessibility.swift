import TerminalCore

/// What VoiceOver says for one key of the key bar (PLAN M10). Pure, so it is tested on
/// Linux; `KeyBarView` only assigns the strings.
///
/// The visible label of a key is often a symbol ("⎋", "←", "^C") that a screen reader
/// reads badly or not at all, so the spoken name comes from the key's *action*:
/// - a key: its name with its modifiers ("Escape", "Control C", "Left arrow", "Colon");
/// - a text macro: what it types ("Types /clear and presses Enter");
/// - a sticky modifier: "Control, sticky modifier", with its state as the value;
/// - a key sequence: its label when that has words in it, else "Key sequence";
/// - the arrow pad button: "Arrow keys", with "shown" / "hidden" as the value. The pad's
///   own keys are ordinary keys ("Up arrow", …).
public struct KeyAccessibility: Hashable, Sendable {
    /// The spoken name.
    public var label: String
    /// What activating the key does, where the name does not say it.
    public var hint: String?

    public init(label: String, hint: String? = nil) {
        self.label = label
        self.hint = hint
    }
}

public enum KeyBarAccessibility {
    /// Macro texts up to this many characters are spoken; longer ones go by their label.
    static let spokenTextLimit = 40

    public static func describe(_ item: KeyBarItem) -> KeyAccessibility {
        guard let action = item.action else { return arrowPadButton }
        return describe(action, visibleLabel: item.label)
    }

    /// The button that shows and hides the arrow pad.
    public static let arrowPadButton = KeyAccessibility(label: "Arrow keys", hint: "Shows or hides the arrow keys")

    /// The arrow pad button's state, for `accessibilityValue`.
    public static func arrowPadValue(shown: Bool) -> String { shown ? "shown" : "hidden" }

    public static func describe(_ action: TerminalAction, visibleLabel: String) -> KeyAccessibility {
        switch action {
        case .key(let event):
            return KeyAccessibility(label: spokenKey(event))
        case .text(let text, let enter):
            return describeText(text, enter: enter, visibleLabel: visibleLabel)
        case .sequence(let steps, _):
            let count = steps.count == 1 ? "1 step" : "\(steps.count) steps"
            return KeyAccessibility(
                label: isSpeakable(visibleLabel) ? visibleLabel : "Key sequence", hint: "Sends a sequence of \(count)")
        case .modifier(let key):
            return KeyAccessibility(
                label: "\(modifierName(key)), sticky modifier",
                hint: "Applies to the next key. Activate twice quickly to lock, once more to turn off.")
        case .paste:
            return KeyAccessibility(label: "Paste", hint: "Pastes the clipboard into the terminal")
        case .voice:
            return KeyAccessibility(label: "Dictate", hint: micHint(pushToTalk: false))
        case .voiceLanguageToggle:
            return KeyAccessibility(label: "Voice language", hint: "Switches the dictation language")
        case .switchSession(.next):
            return KeyAccessibility(label: "Next session")
        case .switchSession(.previous):
            return KeyAccessibility(label: "Previous session")
        case .switchSession(.index(let position)):
            return KeyAccessibility(label: "Session \(position)")
        case .openSessionPicker:
            return KeyAccessibility(label: "Sessions", hint: "Opens the session list")
        case .openMenu:
            return KeyAccessibility(label: "Terminal options", hint: "Opens the terminal's menu")
        }
    }

    /// The mic key's hint. In push-to-talk mode a hold is awkward with a screen reader, so
    /// the key stays a toggle for assistive technologies, and the hint says so.
    public static func micHint(pushToTalk: Bool) -> String {
        pushToTalk
            ? "Hold to talk, release to send. With VoiceOver: double tap to start, double tap again to stop."
            : "Starts or stops voice input"
    }

    /// The state of a sticky modifier key, for `accessibilityValue`.
    public static func value(for phase: StickyModifierPhase) -> String {
        switch phase {
        case .off: "off"
        case .armed: "on for the next key"
        case .locked: "locked"
        }
    }

    /// The page button: what it does and where the bar is.
    public static func pageButton(index: Int, count: Int) -> (label: String, value: String) {
        ("Next key page", count > 0 ? "Page \(index + 1) of \(count)" : "")
    }

    // MARK: Keys

    public static func modifierName(_ key: StickyModifierKey) -> String {
        switch key {
        case .ctrl: "Control"
        case .alt: "Alt"
        case .shift: "Shift"
        }
    }

    /// "Control Shift Left arrow": modifiers in the order Control, Alt, Shift, Command.
    static func spokenKey(_ event: KeyEvent) -> String {
        var words: [String] = []
        if event.modifiers.contains(.control) { words.append("Control") }
        if event.modifiers.contains(.alt) { words.append("Alt") }
        if event.modifiers.contains(.shift) { words.append("Shift") }
        if event.modifiers.contains(.super) { words.append("Command") }
        words.append(keyName(event.key))
        return words.joined(separator: " ")
    }

    static func keyName(_ key: KeyEvent.Key) -> String {
        switch key {
        case .character(let character): characterName(character)
        case .enter: "Enter"
        case .tab: "Tab"
        case .escape: "Escape"
        case .backspace: "Backspace"
        case .delete: "Delete forward"
        case .insert: "Insert"
        case .home: "Home"
        case .end: "End"
        case .pageUp: "Page up"
        case .pageDown: "Page down"
        case .arrowUp: "Up arrow"
        case .arrowDown: "Down arrow"
        case .arrowLeft: "Left arrow"
        case .arrowRight: "Right arrow"
        case .function(let number): "F\(number)"
        }
    }

    /// Letters and digits as they are; punctuation by name, because a screen reader skips
    /// or mumbles a lone symbol.
    static func characterName(_ character: Character) -> String {
        switch character {
        case " ": "Space"
        case ":": "Colon"
        case ";": "Semicolon"
        case "/": "Slash"
        case "\\": "Backslash"
        case "|": "Pipe"
        case "-": "Dash"
        case "_": "Underscore"
        case "~": "Tilde"
        case "`": "Backtick"
        case "'": "Apostrophe"
        case "\"": "Quote"
        case ".": "Period"
        case ",": "Comma"
        case "!": "Exclamation mark"
        case "?": "Question mark"
        case "@": "At sign"
        case "#": "Hash"
        case "$": "Dollar"
        case "%": "Percent"
        case "^": "Caret"
        case "&": "Ampersand"
        case "*": "Asterisk"
        case "+": "Plus"
        case "=": "Equals"
        case "<": "Less than"
        case ">": "Greater than"
        case "(": "Left parenthesis"
        case ")": "Right parenthesis"
        case "[": "Left bracket"
        case "]": "Right bracket"
        case "{": "Left brace"
        case "}": "Right brace"
        default: String(character)
        }
    }

    // MARK: Text macros

    private static func describeText(_ text: String, enter: Bool, visibleLabel: String) -> KeyAccessibility {
        let suffix = enter ? " and presses Enter" : ""
        if text.isEmpty {
            return KeyAccessibility(label: enter ? "Enter" : (isSpeakable(visibleLabel) ? visibleLabel : "Empty text"))
        }
        // A single character is a key, in effect ("Colon").
        if text.count == 1, let character = text.first, !isControl(character) {
            return KeyAccessibility(label: enter ? "Types \(characterName(character))\(suffix)" : characterName(character))
        }
        if text.count <= spokenTextLimit, !text.contains(where: isControl) {
            return KeyAccessibility(label: "Types \(text)\(suffix)")
        }
        // Long, or with control characters (an escape sequence): the label has to do.
        let name = isSpeakable(visibleLabel) ? visibleLabel : "Text macro"
        return KeyAccessibility(label: name, hint: "Types a stored text\(suffix)")
    }

    private static func isControl(_ character: Character) -> Bool {
        character.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F || (0x80...0x9F).contains($0.value) }
    }

    /// A label with at least one letter or digit can be read aloud as it is.
    static func isSpeakable(_ label: String) -> Bool {
        label.contains { $0.isLetter || $0.isNumber }
    }
}
