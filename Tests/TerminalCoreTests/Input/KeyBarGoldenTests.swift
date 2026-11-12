import TerminalCore
import Testing

/// The "Claude Code + Zellij" preset key bar (MoshammerConfig `Presets.claudeZellijKeyBar`), mapped
/// to runtime actions the way the config layer does (Zellij actions resolved to their keys).
/// Bytes come from the real libghostty-vt encoder; ESC is written `^[`.
enum ClaudeZellijPreset {
    static func key(_ name: String, ctrl: Bool = false, alt: Bool = false, shift: Bool = false) -> TerminalAction {
        var modifiers: KeyModifiers = []
        if ctrl { modifiers.insert(.control) }
        if alt { modifiers.insert(.alt) }
        if shift { modifiers.insert(.shift) }
        return .key(KeyEvent(named: name, modifiers: modifiers)!)
    }

    static let tabPrev = TerminalAction.sequence([key("t", ctrl: true), key("h"), key("t", ctrl: true)])
    static let tabNext = TerminalAction.sequence([key("t", ctrl: true), key("l"), key("t", ctrl: true)])

    static let main: [(label: String, action: TerminalAction)] = [
        ("Esc", key("esc")),
        ("Tab", key("tab")),
        ("Ctrl", .modifier(.ctrl)),
        ("Alt", .modifier(.alt)),
        (":", key(":")),
        ("/", key("/")),
        // The preset has one arrow pad button here; these are the four keys of its pad
        // (`SessionKit.KeyBarItem.arrowPad`, checked against this engine in ArrowPadTests).
        ("←", key("left")),
        ("↑", key("up")),
        ("↓", key("down")),
        ("→", key("right")),
        ("/clear⏎", .text("/clear", enter: true)),
        ("◀ Tab", tabPrev),
        ("Tab ▶", tabNext),
        ("Paste", .paste),
        ("Mic", .voice),
    ]

    static let zellij: [(label: String, action: TerminalAction)] = [
        ("Scroll", key("s", ctrl: true)),
        ("PgUp", key("page_up")),
        ("PgDn", key("page_down")),
        ("New tab", .sequence([key("t", ctrl: true), key("n")])),
        ("Sessions", .openSessionPicker),
        ("^C", key("c", ctrl: true)),
        ("DE/EN", .voiceLanguageToggle),
    ]

    static func action(_ label: String) -> TerminalAction {
        (main + zellij).first { $0.label == label }!.action
    }
}

@Suite struct KeyBarGoldenTests {
    private func controller() throws -> (InputController, GhosttyTerminalEngine) {
        let (engine, _) = try makeEngine()
        return (InputController(encoder: engine), engine)
    }

    private func press(_ label: String, _ controller: inout InputController, at time: Double = 0) -> [Shown] {
        shown(controller.perform(ClaudeZellijPreset.action(label), at: time))
    }

    @Test func mainPageKeys() throws {
        var (c, _) = try controller()
        #expect(press("Esc", &c) == [.send("^[")])
        #expect(press("Tab", &c) == [.send("<09>")])
        #expect(press(":", &c) == [.send(":")])
        #expect(press("/", &c) == [.send("/")])
        #expect(press("/clear⏎", &c) == [.send("/clear<0D>")])
        #expect(press("Paste", &c) == [.other(.requestPaste)])
        #expect(press("Mic", &c) == [.other(.startVoice)])
    }

    @Test func arrowsInNormalAndApplicationCursorMode() throws {
        var (c, engine) = try controller()
        #expect(press("↑", &c) == [.send("^[[A")])
        #expect(press("↓", &c) == [.send("^[[B")])
        #expect(press("→", &c) == [.send("^[[C")])
        #expect(press("←", &c) == [.send("^[[D")])
        engine.feed("\(esc)[?1h")
        #expect(press("↑", &c) == [.send("^[OA")])
        #expect(press("↓", &c) == [.send("^[OB")])
        #expect(press("→", &c) == [.send("^[OC")])
        #expect(press("←", &c) == [.send("^[OD")])
        // Sticky Alt keeps the CSI form in application cursor mode.
        _ = press("Alt", &c)
        #expect(press("↑", &c) == [.send("^[[1;3A"), .other(.modifierStateChanged(.allOff))])
    }

    @Test func zellijTabSequencesAreOneWrite() throws {
        var (c, _) = try controller()
        // Ctrl+t, h, Ctrl+t and Ctrl+t, l, Ctrl+t (Zellij 0.45.1 defaults, docs/config.md).
        #expect(press("◀ Tab", &c) == [.send("<14>h<14>")])
        #expect(press("Tab ▶", &c) == [.send("<14>l<14>")])
    }

    @Test func stickyCtrlThenSoftKeyboardC() throws {
        var (c, _) = try controller()
        #expect(press("Ctrl", &c) == [.other(.modifierStateChanged(StickyModifierState(ctrl: .armed)))])
        #expect(shown(c.insertText("c")) == [.send("<03>"), .other(.modifierStateChanged(.allOff))])
        // An auto-capitalized "C" is still Ctrl-C, not the CSI u Ctrl+Shift+C.
        _ = press("Ctrl", &c, at: 10)
        #expect(sent(c.insertText("C")) == "<03>")
    }

    @Test func stickyCtrlOnAKeyBarKey() throws {
        var (c, _) = try controller()
        _ = press("Ctrl", &c)
        #expect(sent(c.perform(ClaudeZellijPreset.key("c"), at: 1)) == "<03>")
        _ = press("Ctrl", &c, at: 5)
        #expect(sent(c.perform(ClaudeZellijPreset.key("left"), at: 6)) == "^[[1;5D")
    }

    @Test func stickyAltThenX() throws {
        var (c, _) = try controller()
        _ = press("Alt", &c)
        #expect(shown(c.insertText("x")) == [.send("^[x"), .other(.modifierStateChanged(.allOff))])
        #expect(sent(c.insertText("x")) == "x")
    }

    @Test func zellijPage() throws {
        var (c, _) = try controller()
        #expect(press("Scroll", &c) == [.send("<13>")])
        #expect(press("PgUp", &c) == [.send("^[[5~")])
        #expect(press("PgDn", &c) == [.send("^[[6~")])
        #expect(press("New tab", &c) == [.send("<14>n")])
        #expect(press("Sessions", &c) == [.other(.openSessionPicker)])
        #expect(press("^C", &c) == [.send("<03>")])
        #expect(press("DE/EN", &c) == [.other(.toggleVoiceLanguage)])
    }

    @Test func sequenceWithDelayKeepsOrder() throws {
        var (c, _) = try controller()
        // `y⏎ slow` from docs/config.md: { sequence = [{ text = "y" }, { key = "enter" }], delay_ms = 50 }
        let slow = TerminalAction.sequence([.text("y", enter: false), ClaudeZellijPreset.key("enter")], delay: .milliseconds(50))
        #expect(shown(c.perform(slow, at: 0)) == [.send("y"), .other(.delay(.milliseconds(50))), .send("<0D>")])
        // Literal text is sent as written, control characters included.
        #expect(shown(c.perform(.text("\u{1b}[A", enter: false), at: 0)) == [.send("^[[A")])
    }

    @Test func everyPresetButtonProducesSomething() throws {
        var (c, _) = try controller()
        for (label, action) in ClaudeZellijPreset.main + ClaudeZellijPreset.zellij {
            #expect(!c.perform(action, at: Double(label.count) * 10).isEmpty, "\(label)")
            _ = c.clearModifiers()
        }
    }

    @Test func configKeyNames() {
        #expect(KeyEvent.Key(named: "esc") == .escape)
        #expect(KeyEvent.Key(named: "page_down") == .pageDown)
        #expect(KeyEvent.Key(named: "space") == .character(" "))
        #expect(KeyEvent.Key(named: "f") == .character("f"))
        #expect(KeyEvent.Key(named: "f12") == .function(12))
        #expect(KeyEvent.Key(named: ":") == .character(":"))
        #expect(KeyEvent.Key(named: "f0") == nil)
        #expect(KeyEvent.Key(named: "escape") == nil)
        #expect(StickyModifierKey(rawValue: "ctrl") == .ctrl)
        #expect(StickyModifierKey(rawValue: "alt") == .alt)
    }
}
