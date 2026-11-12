import Testing
@testable import MoshammerConfig

@Suite struct ActionDraftTests {
    /// One action of every kind, nested sequences included.
    static let samples: [Action] = [
        .key("esc"), .key("t", ctrl: true), .key("up", alt: true, shift: true), .key(":"), .key("f12", ctrl: true, alt: true, shift: true),
        .text("/clear", enter: true), .text("\u{1B}[A"), .text("a\\b\tc\nd\r\u{01}\u{7F}é漢"), .text("", enter: true),
        .sequence([.key("t", ctrl: true), .key("l")]),
        .sequence([.text("y"), .key("enter")], delayMs: 50),
        .sequence([.sequence([.key("a"), .zellij("tab_next")], delayMs: 5), .paste, .modifier(.alt)], delayMs: 5000),
        .sequence([]),
        .modifier(.ctrl), .modifier(.alt),
        .paste, .voice, .voiceLanguageToggle, .openSessionPicker, .openMenu, .dpad,
        .switchSession(.next), .switchSession(.previous), .switchSession(.index(1)), .switchSession(.index(7)),
        .zellij("tab_next"),
    ]

    @Test func everyKindRoundTrips() {
        for action in Self.samples {
            #expect(ActionDraft(action).action == action, "\(action)")
        }
    }

    @Test func draftKindMatchesActionKind() {
        let kinds = Self.samples.map { ActionDraft($0).kind }
        #expect(Set(kinds) == Set(ActionDraft.Kind.allCases))
    }

    @Test func unknownKeysSurviveEditingButNotAKindChange() {
        let original = Action(.key(KeyChord("up")), extra: ["future": .integer(1)])
        var draft = ActionDraft(original)
        draft.alt = true
        #expect(draft.action == Action(.key(KeyChord("up", alt: true)), extra: ["future": .integer(1)]))
        draft.kind = .text
        draft.text = "x"
        #expect(draft.action == .text("x"))
        // Back to the original kind: its unknown keys are still there.
        draft.kind = .key
        #expect(draft.action.extra == ["future": .integer(1)])
    }

    @Test func unknownKeysInsideSequenceStepsSurvive() {
        let step = Action(.key(KeyChord("down")), extra: ["future_in_step": .integer(1)])
        let original = Action(.sequence([step], delayMs: 5), extra: ["future_seq": .boolean(true)])
        var draft = ActionDraft(original)
        draft.delayMs = 10
        draft.steps.append(ActionDraft(.paste))
        #expect(draft.action == Action(.sequence([step, .paste], delayMs: 10), extra: ["future_seq": .boolean(true)]))
    }

    @Test func newDraftsAreValidOnceFilledIn() {
        var config = Presets.defaultConfiguration
        var draft = ActionDraft(kind: .sequence)
        var first = ActionDraft(kind: .text)
        first.text = "y"
        draft.steps = [first, ActionDraft(kind: .key)]
        draft.delayMs = 50
        config.keyBars[0].pages[0].buttons.append(KeyBarButton("y⏎", draft.action))
        #expect(config.validate().filter { $0.severity == .error }.isEmpty)
        #expect(draft.action == .sequence([.text("y"), .key("esc")], delayMs: 50))
    }

    @Test func textEscapesAreReadableAndReversible() {
        #expect(TextEscapes.readable("\u{1B}[A") == "\\e[A")
        #expect(TextEscapes.readable("a\tb\nc\r") == "a\\tb\\nc\\r")
        #expect(TextEscapes.readable("C:\\dir") == "C:\\\\dir")
        #expect(TextEscapes.readable("\u{03}\u{7F}") == "\\x03\\x7f")
        #expect(TextEscapes.parse("\\e[A") == "\u{1B}[A")
        #expect(TextEscapes.parse("\\x1b[B\\x1B") == "\u{1B}[B\u{1B}")
        // Not an escape: stays as typed.
        #expect(TextEscapes.parse("50\\% \\q \\x") == "50\\% \\q \\x")
        #expect(TextEscapes.parse("\\xzz\\") == "\\xzz\\")
        // \x80 and above are not single bytes of UTF-8 text.
        #expect(TextEscapes.parse("\\xff") == "\\xff")
        for raw in ["", "plain", "\\e", "\\\\e", "\\", "a\\x41", "\u{1B}\u{1B}\\", "tab\there", "é漢🙂\u{00}"] {
            #expect(TextEscapes.parse(TextEscapes.readable(raw)) == raw, "\(raw.debugDescription)")
        }
    }

    @Test func summaries() {
        #expect(Action.key("t", ctrl: true).summary == "Ctrl+T")
        #expect(Action.key("page_up", alt: true, shift: true).summary == "Alt+Shift+Page Up")
        #expect(Action.key("f5").summary == "F5")
        #expect(Action.key(":").summary == ":")
        #expect(Action.text("/clear", enter: true).summary == "\"/clear\" ⏎")
        #expect(Action.text("\u{1B}[A").summary == "\"\\e[A\"")
        #expect(Action.sequence([.key("t", ctrl: true), .key("l")]).summary == "2 steps: Ctrl+T, L")
        #expect(Action.sequence([.key("a")], delayMs: 50).summary == "1 step: A (50 ms apart)")
        #expect(Action.zellij("tab_next").summary == "Zellij: tab_next")
        #expect(Action.switchSession(.index(2)).summary == "Session 2")
        #expect(Action.modifier(.alt).summary == "Sticky Alt")
    }
}
