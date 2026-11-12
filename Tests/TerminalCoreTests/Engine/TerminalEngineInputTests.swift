import TerminalCore
import Testing

/// Golden tests for input encoding. Expected values are the xterm sequences
/// every terminfo entry for `xterm-256color` assumes; ESC is written `^[`.
@Suite struct TerminalEngineInputTests {
    private func key(
        _ engine: GhosttyTerminalEngine, _ key: KeyEvent.Key, _ modifiers: KeyModifiers = []
    ) -> String? {
        visible(engine.encodeKey(KeyEvent(key, modifiers: modifiers)))
    }

    private func char(
        _ engine: GhosttyTerminalEngine, _ character: Character, _ modifiers: KeyModifiers = []
    ) -> String? {
        visible(engine.encodeKey(KeyEvent(character, modifiers: modifiers)))
    }

    // MARK: Keys

    @Test func arrowsInNormalAndApplicationCursorMode() throws {
        let (engine, _) = try makeEngine()
        #expect(key(engine, .arrowUp) == "^[[A")
        #expect(key(engine, .arrowDown) == "^[[B")
        #expect(key(engine, .arrowRight) == "^[[C")
        #expect(key(engine, .arrowLeft) == "^[[D")

        engine.feed("\(esc)[?1h")  // DECCKM on
        #expect(key(engine, .arrowUp) == "^[OA")
        #expect(key(engine, .arrowDown) == "^[OB")
        #expect(key(engine, .arrowRight) == "^[OC")
        #expect(key(engine, .arrowLeft) == "^[OD")

        engine.feed("\(esc)[?1l")
        #expect(key(engine, .arrowUp) == "^[[A")
    }

    @Test func modifiedArrows() throws {
        let (engine, _) = try makeEngine()
        #expect(key(engine, .arrowUp, .alt) == "^[[1;3A")
        #expect(key(engine, .arrowDown, .alt) == "^[[1;3B")
        #expect(key(engine, .arrowUp, .shift) == "^[[1;2A")
        #expect(key(engine, .arrowLeft, .control) == "^[[1;5D")
        #expect(key(engine, .arrowRight, [.control, .shift]) == "^[[1;6C")
        // Modified arrows keep the CSI form in application cursor mode.
        engine.feed("\(esc)[?1h")
        #expect(key(engine, .arrowUp, .alt) == "^[[1;3A")
    }

    @Test func controlCharacters() throws {
        let (engine, _) = try makeEngine()
        #expect(char(engine, "c", .control) == "<03>")
        // Ctrl-Shift-C is deliberately distinct from Ctrl-C (libghostty, Kitty).
        #expect(char(engine, "C", .control) == "^[[99;6u")
        #expect(char(engine, "c", [.control, .shift]) == "^[[99;6u")
        #expect(char(engine, "a", .control) == "<01>")
        #expect(char(engine, "d", .control) == "<04>")
        #expect(char(engine, "z", .control) == "<1A>")
        // Ctrl-[, Ctrl-I, Ctrl-M alias Escape, Tab, Enter.
        #expect(char(engine, "[", .control) == "^[")
        #expect(char(engine, "i", .control) == "<09>")
        #expect(char(engine, "m", .control) == "<0D>")
        #expect(char(engine, "[", [.control, .alt]) == "^[^[")
        #expect(char(engine, "h", .control) == "<08>")
        #expect(char(engine, "j", .control) == "<0A>")
        #expect(char(engine, "\\", .control) == "<1C>")
        #expect(char(engine, "]", .control) == "<1D>")
        #expect(char(engine, " ", .control) == "<00>")
        // A raw control character is the same key.
        #expect(char(engine, "\u{03}") == "<03>")
    }

    @Test func altPrefixesEscape() throws {
        let (engine, _) = try makeEngine()
        #expect(char(engine, "x", .alt) == "^[x")
        #expect(char(engine, "X", .alt) == "^[X")
        #expect(char(engine, ".", .alt) == "^[.")
        #expect(char(engine, "c", [.alt, .control]) == "^[<03>")
        #expect(key(engine, .enter, .alt) == "^[<0D>")
        #expect(key(engine, .backspace, .alt) == "^[<7F>")
    }

    @Test func plainCharacters() throws {
        let (engine, _) = try makeEngine()
        #expect(char(engine, "a") == "a")
        #expect(char(engine, "A") == "A")
        #expect(char(engine, "a", .shift) == "A")
        #expect(char(engine, "1", .shift) == "!")
        #expect(char(engine, ":") == ":")
        #expect(char(engine, "/") == "/")
        #expect(char(engine, " ") == " ")
        #expect(engine.encodeKey(KeyEvent("\u{00E4}")) == Array("\u{00E4}".utf8))  // ä
        #expect(engine.encodeKey(KeyEvent("\u{65E5}")) == Array("\u{65E5}".utf8))
        let family: Character = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        #expect(engine.encodeKey(KeyEvent(family)) == Array(String(family).utf8))
    }

    @Test func tabEnterBackspaceEscape() throws {
        let (engine, _) = try makeEngine()
        #expect(key(engine, .tab) == "<09>")
        #expect(key(engine, .tab, .shift) == "^[[Z")
        #expect(key(engine, .enter) == "<0D>")
        #expect(key(engine, .backspace) == "<7F>")
        #expect(key(engine, .backspace, .control) == "<08>")
        #expect(key(engine, .escape) == "^[")
        // The same keys given as the characters they type.
        #expect(char(engine, "\t") == "<09>")
        #expect(char(engine, "\r") == "<0D>")
        #expect(char(engine, "\u{1b}") == "^[")
        #expect(char(engine, "\u{7f}") == "<7F>")
    }

    @Test func functionKeys() throws {
        let (engine, _) = try makeEngine()
        let expected = [
            "^[OP", "^[OQ", "^[OR", "^[OS",
            "^[[15~", "^[[17~", "^[[18~", "^[[19~",
            "^[[20~", "^[[21~", "^[[23~", "^[[24~",
        ]
        for (index, sequence) in expected.enumerated() {
            #expect(key(engine, .function(index + 1)) == sequence, "F\(index + 1)")
        }
        #expect(key(engine, .function(1), .shift) == "^[[1;2P")
        #expect(key(engine, .function(5), .control) == "^[[15;5~")
        #expect(key(engine, .function(0)) == nil)
        #expect(key(engine, .function(26)) == nil)
    }

    @Test func navigationKeys() throws {
        let (engine, _) = try makeEngine()
        #expect(key(engine, .home) == "^[[H")
        #expect(key(engine, .end) == "^[[F")
        #expect(key(engine, .pageUp) == "^[[5~")
        #expect(key(engine, .pageDown) == "^[[6~")
        #expect(key(engine, .insert) == "^[[2~")
        #expect(key(engine, .delete) == "^[[3~")
        #expect(key(engine, .pageUp, .shift) == "^[[5;2~")

        engine.feed("\(esc)[?1h")
        #expect(key(engine, .home) == "^[OH")
        #expect(key(engine, .end) == "^[OF")
        #expect(key(engine, .pageUp) == "^[[5~")
    }

    @Test func kittyKeyboardProtocolIsRespected() throws {
        let (engine, _) = try makeEngine()
        engine.feed("\(esc)[>1u")  // push flags: disambiguate escape codes
        #expect(engine.modes.kittyKeyboardFlags == [.disambiguate])
        #expect(char(engine, "c", .control) == "^[[99;5u")
        #expect(key(engine, .escape) == "^[[27u")
        // With the protocol on, Ctrl-[ is no longer ambiguous with Escape.
        #expect(char(engine, "[", .control) == "^[[91;5u")
        #expect(char(engine, "a") == "a")
        engine.feed("\(esc)[<u")  // pop
        #expect(char(engine, "c", .control) == "<03>")
    }

    // MARK: Mouse

    @Test func sgrMouseWheel() throws {
        let (engine, _) = try makeEngine()
        let up = MouseEvent.wheel(.wheelUp, column: 2, row: 3)
        let down = MouseEvent.wheel(.wheelDown, column: 2, row: 3)

        // Mouse reporting off: nothing to send.
        #expect(engine.encodeMouse(up) == nil)
        #expect(engine.encodeMouse(down) == nil)

        engine.feed("\(esc)[?1000h\(esc)[?1006h")
        #expect(visible(engine.encodeMouse(up)) == "^[[<64;3;4M")
        #expect(visible(engine.encodeMouse(down)) == "^[[<65;3;4M")
        // Repeated steps at the same cell are all reported.
        #expect(visible(engine.encodeMouse(up)) == "^[[<64;3;4M")
        #expect(visible(engine.encodeMouse(MouseEvent.wheel(.wheelUp, column: 0, row: 0, modifiers: .control)))
            == "^[[<80;1;1M")

        engine.feed("\(esc)[?1000l")
        #expect(engine.encodeMouse(up) == nil)
        #expect(engine.encodeMouse(down) == nil)
    }

    @Test func mouseWheelUsesTheCellSizeFromResize() throws {
        let (engine, _) = try makeEngine()
        try engine.resize(cols: 80, rows: 24, cellWidthPx: 10, cellHeightPx: 20)
        engine.feed("\(esc)[?1000h\(esc)[?1006h")
        #expect(visible(engine.encodeMouse(.wheel(.wheelUp, column: 79, row: 23))) == "^[[<64;80;24M")
        let pixel = MouseEvent(action: .press, button: .wheelDown, position: .pixel(x: 25, y: 45))
        #expect(visible(engine.encodeMouse(pixel)) == "^[[<65;3;3M")

        engine.feed("\(esc)[?1016h")  // SGR pixel coordinates
        #expect(visible(engine.encodeMouse(pixel)) == "^[[<65;25;45M")
    }

    @Test func mouseButtonsAndMotion() throws {
        let (engine, _) = try makeEngine()
        let press = MouseEvent(action: .press, button: .left, position: .cell(column: 0, row: 0))
        let drag = MouseEvent(action: .motion, button: .left, position: .cell(column: 1, row: 0))
        let release = MouseEvent(action: .release, button: .left, position: .cell(column: 1, row: 0))
        let hover = MouseEvent(action: .motion, button: nil, position: .cell(column: 5, row: 5))
        #expect(engine.encodeMouse(press) == nil)

        // Normal tracking: presses and releases, no motion.
        engine.feed("\(esc)[?1000h\(esc)[?1006h")
        #expect(visible(engine.encodeMouse(press)) == "^[[<0;1;1M")
        #expect(engine.encodeMouse(drag) == nil)
        #expect(visible(engine.encodeMouse(release)) == "^[[<0;2;1m")
        #expect(visible(engine.encodeMouse(MouseEvent(action: .press, button: .right, position: .cell(column: 4, row: 2))))
            == "^[[<2;5;3M")
        _ = engine.encodeMouse(MouseEvent(action: .release, button: .right, position: .cell(column: 4, row: 2)))

        // Button tracking: motion only while a button is down.
        engine.feed("\(esc)[?1002h")
        #expect(engine.encodeMouse(hover) == nil)
        #expect(visible(engine.encodeMouse(press)) == "^[[<0;1;1M")
        #expect(visible(engine.encodeMouse(drag)) == "^[[<32;2;1M")
        #expect(engine.encodeMouse(drag) == nil, "motion within the same cell is not repeated")
        #expect(visible(engine.encodeMouse(release)) == "^[[<0;2;1m")
        #expect(engine.encodeMouse(hover) == nil)

        // Any-event tracking: hover too.
        engine.feed("\(esc)[?1003h")
        #expect(visible(engine.encodeMouse(hover)) == "^[[<35;6;6M")
    }

    @Test func legacyX10MouseFormat() throws {
        let (engine, _) = try makeEngine()
        engine.feed("\(esc)[?1000h")  // no 1006: classic encoding, value + 32
        #expect(engine.encodeMouse(.wheel(.wheelUp, column: 0, row: 0)) == [0x1B, 0x5B, 0x4D, 96, 33, 33])
    }

    // MARK: Paste

    @Test func bracketedPasteWrapping() throws {
        let (engine, _) = try makeEngine()
        // Off: newlines become carriage returns, as if typed.
        #expect(visible(engine.encodePaste("ls -la")) == "ls -la")
        #expect(visible(engine.encodePaste("one\ntwo\n")) == "one<0D>two<0D>")

        engine.feed("\(esc)[?2004h")
        #expect(engine.modes.bracketedPaste)
        #expect(visible(engine.encodePaste("ls -la")) == "^[[200~ls -la^[[201~")
        #expect(visible(engine.encodePaste("one\ntwo\n")) == "^[[200~one<0A>two<0A>^[[201~")
        #expect(engine.encodePaste("\u{65E5}\u{672C}") == Array("\(esc)[200~\u{65E5}\u{672C}\(esc)[201~".utf8))

        engine.feed("\(esc)[?2004l")
        #expect(visible(engine.encodePaste("ls -la")) == "ls -la")
        #expect(engine.encodePaste("") == [])
    }

    @Test func pasteCannotBreakOutOfTheBrackets() throws {
        let (engine, _) = try makeEngine()
        engine.feed("\(esc)[?2004h")
        let hostile = "safe\(esc)[201~rm -rf ~\n"
        let encoded = try #require(visible(engine.encodePaste(hostile)))
        #expect(encoded.hasPrefix("^[[200~"))
        #expect(encoded.hasSuffix("^[[201~"))
        // The only end marker is the final one.
        #expect(encoded.split(separator: "^[[201~", omittingEmptySubsequences: false).count == 2)
        #expect(!encoded.dropFirst(7).dropLast(7).contains("^["))
    }

    @Test func pasteSafetyCheck() {
        #expect(GhosttyTerminalEngine.isPasteSafe("ls -la"))
        #expect(GhosttyTerminalEngine.isPasteSafe(""))
        #expect(GhosttyTerminalEngine.isPasteSafe("\u{65E5}\u{672C} text"))
        #expect(!GhosttyTerminalEngine.isPasteSafe("ls\nrm -rf ~"))
        #expect(!GhosttyTerminalEngine.isPasteSafe("ls\r"))
        #expect(!GhosttyTerminalEngine.isPasteSafe("x\(esc)[201~y"))
    }

    // MARK: Focus

    @Test func focusEncoding() throws {
        let (engine, _) = try makeEngine()
        #expect(engine.encodeFocus(true) == nil)
        #expect(engine.encodeFocus(false) == nil)
        engine.feed("\(esc)[?1004h")
        #expect(visible(engine.encodeFocus(true)) == "^[[I")
        #expect(visible(engine.encodeFocus(false)) == "^[[O")
        engine.feed("\(esc)[?1004l")
        #expect(engine.encodeFocus(true) == nil)
    }
}
