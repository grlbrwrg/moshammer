/// Something the host must do on behalf of the `InputController`, in order.
public enum InputEffect: Hashable, Sendable {
    /// Write these bytes to the transport.
    case send([UInt8])
    /// Wait before performing the following effects (sequence delays).
    case delay(Duration)
    /// Read the pasteboard and call `InputController.paste(_:confirmed:)`.
    case requestPaste
    case startVoice
    case toggleVoiceLanguage
    case switchSession(SessionSwitchTarget)
    case openSessionPicker
    /// Show the terminal's options menu.
    case openMenu
    /// The sticky modifier highlight changed; the new state is attached.
    case modifierStateChanged(StickyModifierState)
    /// Call `TerminalEngine.scrollViewport(byRows:)` with this count
    /// (negative = up, into history).
    case scrollViewport(rows: Int)
    /// Wheel mode, but the remote program has mouse reporting off, so the
    /// scroll did nothing. Emitted once until a wheel step succeeds again; the
    /// UI may show a hint. The mode is never switched automatically (ADR 0003).
    case wheelUnavailable
}

/// Why a paste needs confirmation.
public struct PasteConcerns: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// The text has a line break (`\n`, `\r` or `\r\n`).
    public static let multiline = PasteConcerns(rawValue: 1 << 0)
    /// The engine's paste-safety check failed: a line terminator or the
    /// bracketed-paste end marker could run a command without Enter.
    public static let unsafe = PasteConcerns(rawValue: 1 << 1)
}

/// The result of `InputController.paste(_:confirmed:)`.
public enum PasteOutcome: Hashable, Sendable {
    /// Perform these effects (empty for empty text).
    case send([InputEffect])
    /// Ask the user, then call `paste(_:confirmed: true)`.
    case needsConfirmation(PasteConcerns, lineCount: Int)
}

/// The single path for all user input: key bar buttons, gesture actions,
/// scroll gestures, soft-keyboard text and hardware keys. A pure state
/// machine: it performs no I/O and returns `InputEffect`s for the host.
///
/// ## Sticky modifiers
/// Taps (`perform(.modifier(m), at:)`), per modifier:
/// - off → armed (one-shot)
/// - armed, tapped again within `modifierDoubleTapInterval` (0.35 s) of the
///   arming tap → locked
/// - armed, tapped again later → off (cancels the one-shot)
/// - locked → off
///
/// Active (armed or locked) modifiers are added to:
/// - `.key` actions performed directly (key bar keys, gesture keys, hardware
///   keys), and
/// - text typed on the soft keyboard (`insertText`, `deleteBackward`).
///
/// They are *not* applied to, and not consumed by, `.text` macros,
/// `.sequence`s (sent verbatim, so Zellij bindings stay intact), scroll steps,
/// paste or the non-input actions. One-shot (armed) modifiers turn off after
/// the first key or character they applied to; locked ones stay.
///
/// ## Soft-keyboard text
/// - Each `Character` is encoded as a key press through the engine, so
///   terminal modes (Kitty keyboard protocol, …) are respected. Characters are
///   never transformed: quotes and dashes go out as typed.
/// - `"\n"`, `"\r"` and `"\r\n"` are the Enter key; `"\t"` is the Tab key.
/// - With Ctrl active and Shift not, an uppercase ASCII letter is lowercased
///   first: the soft keyboard may auto-capitalize, and the engine encodes
///   Ctrl+uppercase as Ctrl+Shift (a CSI u sequence), not as the control
///   character.
/// - **Multi-character insertions** (dictation, autocomplete, keyboard
///   suggestions) apply the active modifiers to the *first* character only,
///   the rest is sent as plain text; one-shot modifiers are then consumed.
///   This also holds for locked modifiers, so a locked Ctrl never turns a
///   dictated sentence into control characters.
///
/// ## Effects
/// Adjacent `.send` effects are merged into one, so a sequence without delay
/// is a single transport write.
public struct InputController: Sendable {
    /// Two taps on a sticky modifier within this many seconds lock it.
    /// Matches `GestureThresholds.doubleTapInterval`.
    public static let defaultModifierDoubleTapInterval = 0.35

    public var encoder: any TerminalInputEncoder
    /// Ask before pasting text with line breaks or text that fails the paste
    /// safety check (profile `paste_confirm_multiline`).
    public var confirmMultilinePaste: Bool
    private var sticky: StickyModifierMachine
    private var scrollTranslator: ScrollTranslator
    /// True after a wheel step could not be encoded (mouse reporting off),
    /// until one succeeds.
    public private(set) var wheelUnavailable = false

    public init(
        encoder: any TerminalInputEncoder,
        scroll: ScrollConfiguration = ScrollConfiguration(),
        confirmMultilinePaste: Bool = true,
        modifierDoubleTapInterval: Double = InputController.defaultModifierDoubleTapInterval
    ) {
        self.encoder = encoder
        self.confirmMultilinePaste = confirmMultilinePaste
        self.sticky = StickyModifierMachine(doubleTapInterval: modifierDoubleTapInterval)
        self.scrollTranslator = ScrollTranslator(configuration: scroll)
    }

    // MARK: State

    /// Sticky modifier phases, for key bar highlighting.
    public var modifierState: StickyModifierState { sticky.state }

    public var scrollConfiguration: ScrollConfiguration {
        get { scrollTranslator.configuration }
        set { scrollTranslator.configuration = newValue }
    }

    /// Turns every sticky modifier off (for example when switching sessions).
    public mutating func clearModifiers() -> [InputEffect] {
        let before = sticky.state
        sticky.reset()
        return before == sticky.state ? [] : [.modifierStateChanged(sticky.state)]
    }

    /// Turns off the sticky modifiers that are not in `keys`; the others keep their state.
    /// For a key bar that changed under a live session: a modifier whose key is gone could
    /// not be turned off again.
    public mutating func clearModifiers(except keys: Set<StickyModifierKey>) -> [InputEffect] {
        let before = sticky.state
        for key in StickyModifierKey.allCases where !keys.contains(key) { sticky.clear(key) }
        return before == sticky.state ? [] : [.modifierStateChanged(sticky.state)]
    }

    // MARK: Actions

    /// Performs an action from the key bar, a gesture, or a hardware key
    /// (`.key`). `time` (seconds, monotonic) is used for the double tap that
    /// locks a sticky modifier.
    public mutating func perform(_ action: TerminalAction, at time: Double) -> [InputEffect] {
        var out = EffectList()
        switch action {
        case .key(let event):
            let active = sticky.state.activeModifiers
            var event = event
            event.modifiers.formUnion(active)
            out.send(encoder.encodeKey(event))
            consumeOneShots(if: active, into: &out)
        case .modifier(let key):
            let before = sticky.state
            sticky.tap(key, at: time)
            if sticky.state != before { out.append(.modifierStateChanged(sticky.state)) }
        default:
            appendVerbatim(action, into: &out)
        }
        return out.effects
    }

    /// Soft-keyboard text (`UIKeyInput.insertText`). See the type docs for
    /// the rules.
    public mutating func insertText(_ text: String) -> [InputEffect] {
        guard !text.isEmpty else { return [] }
        var out = EffectList()
        let active = sticky.state.activeModifiers
        for (index, character) in text.enumerated() {
            out.send(encodeTyped(character, modifiers: index == 0 ? active : []))
        }
        consumeOneShots(if: active, into: &out)
        return out.effects
    }

    /// Soft-keyboard backspace (`UIKeyInput.deleteBackward`): the Backspace
    /// key, with active sticky modifiers (Alt+Backspace deletes a word).
    public mutating func deleteBackward() -> [InputEffect] {
        perform(.key(KeyEvent(.backspace)), at: 0)
    }

    // MARK: Paste

    /// Pastes text read from the pasteboard, encoded by the engine (bracketed
    /// when the remote program enabled mode 2004).
    ///
    /// Confirmation matrix: when `confirmMultilinePaste` is on and the text is
    /// multi-line or fails `TerminalEngine.isPasteSafe`, the outcome is
    /// `.needsConfirmation` unless `confirmed` is true. With the setting off,
    /// text is always sent.
    public func paste(_ text: String, confirmed: Bool = false) -> PasteOutcome {
        guard !text.isEmpty else { return .send([]) }
        if confirmMultilinePaste, !confirmed {
            let concerns = Self.pasteConcerns(text)
            if !concerns.isEmpty { return .needsConfirmation(concerns, lineCount: Self.lineCount(text)) }
        }
        let bytes = encoder.encodePaste(text)
        return .send(bytes.isEmpty ? [] : [.send(bytes)])
    }

    /// What could make pasting `text` risky.
    public static func pasteConcerns(_ text: String) -> PasteConcerns {
        var concerns: PasteConcerns = []
        if text.contains(where: \.isNewline) { concerns.insert(.multiline) }
        if !GhosttyTerminalEngine.isPasteSafe(text) { concerns.insert(.unsafe) }
        return concerns
    }

    /// Lines in `text`, counting `\n`, `\r` and `\r\n` as breaks; a trailing
    /// break does not start a new line.
    public static func lineCount(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let breaks = text.reduce(0) { $0 + ($1.isNewline ? 1 : 0) }
        return text.last!.isNewline ? breaks : breaks + 1
    }

    // MARK: Scrolling

    /// Starts a vertical scroll gesture.
    public mutating func scrollBegan(at time: Double) {
        scrollTranslator.began(at: time)
    }

    /// A vertical pan delta (points, positive = finger down) during a scroll
    /// gesture. `column`/`row` is the viewport cell under the finger, used
    /// for wheel events.
    public mutating func scrollChanged(
        deltaY: Double, at time: Double, cellHeight: Double, column: Int, row: Int
    ) -> [InputEffect] {
        let steps = scrollTranslator.changed(deltaY: deltaY, at: time, cellHeight: cellHeight)
        return scroll(steps: steps, column: column, row: row)
    }

    /// Ends the scroll gesture; leftover fractions are dropped.
    public mutating func scrollEnded() {
        scrollTranslator.ended()
    }

    /// Effects for whole scroll steps (positive = up) in the configured mode.
    public mutating func scroll(steps: Int, column: Int, row: Int) -> [InputEffect] {
        guard steps != 0 else { return [] }
        var out = EffectList()
        let up = steps > 0
        switch scrollTranslator.configuration.mode {
        case .wheel:
            let event = MouseEvent.wheel(up ? .wheelUp : .wheelDown, column: column, row: row)
            for _ in 0..<abs(steps) {
                guard let bytes = encoder.encodeMouse(event) else {
                    if !wheelUnavailable {
                        wheelUnavailable = true
                        out.append(.wheelUnavailable)
                    }
                    break
                }
                wheelUnavailable = false
                out.send(bytes)
            }
        case .keys(let upAction, let downAction):
            for _ in 0..<abs(steps) { appendVerbatim(up ? upAction : downAction, into: &out) }
        case .scrollback:
            out.append(.scrollViewport(rows: -steps))
        }
        return out.effects
    }

    // MARK: Helpers

    private mutating func consumeOneShots(if active: KeyModifiers, into out: inout EffectList) {
        guard !active.isEmpty else { return }
        let before = sticky.state
        sticky.consumeOneShots()
        if sticky.state != before { out.append(.modifierStateChanged(sticky.state)) }
    }

    /// Expands an action without sticky modifiers (macros, sequence steps,
    /// scroll keys).
    private func appendVerbatim(_ action: TerminalAction, into out: inout EffectList) {
        switch action {
        case .key(let event):
            out.send(encoder.encodeKey(event))
        case .text(let text, let enter):
            out.send(Array(text.utf8))
            if enter { out.send(encoder.encodeKey(KeyEvent(.enter))) }
        case .sequence(let steps, let delay):
            for (index, step) in steps.enumerated() {
                if index > 0, delay > .zero { out.append(.delay(delay)) }
                appendVerbatim(step, into: &out)
            }
        case .modifier:
            // Inside a sequence a modifier tap has no meaning; ignored.
            break
        case .paste: out.append(.requestPaste)
        case .voice: out.append(.startVoice)
        case .voiceLanguageToggle: out.append(.toggleVoiceLanguage)
        case .switchSession(let target): out.append(.switchSession(target))
        case .openSessionPicker: out.append(.openSessionPicker)
        case .openMenu: out.append(.openMenu)
        }
    }

    /// One typed character as key bytes.
    private func encodeTyped(_ character: Character, modifiers: KeyModifiers) -> [UInt8]? {
        let key: KeyEvent.Key
        switch character {
        case "\n", "\r", "\r\n": key = .enter
        case "\t": key = .tab
        default:
            var character = character
            if modifiers.contains(.control), !modifiers.contains(.shift),
               let ascii = character.asciiValue, (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(ascii) {
                character = Character(Unicode.Scalar(ascii + 0x20))
            }
            key = .character(character)
        }
        if let bytes = encoder.encodeKey(KeyEvent(key, modifiers: modifiers)) { return bytes }
        // The engine has no key for it (e.g. a stray control character):
        // send the text as typed.
        return modifiers.isEmpty ? Array(String(character).utf8) : nil
    }
}

/// Builds an effect list, merging adjacent sends.
private struct EffectList {
    var effects: [InputEffect] = []

    mutating func send(_ bytes: [UInt8]?) {
        guard let bytes, !bytes.isEmpty else { return }
        if case .send(let previous) = effects.last {
            effects[effects.count - 1] = .send(previous + bytes)
        } else {
            effects.append(.send(bytes))
        }
    }

    mutating func append(_ effect: InputEffect) {
        if case .send(let bytes) = effect { send(bytes) } else { effects.append(effect) }
    }
}
