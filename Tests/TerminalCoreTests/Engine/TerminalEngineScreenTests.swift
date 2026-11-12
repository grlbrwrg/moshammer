import TerminalCore
import Testing

@Suite struct TerminalEngineScreenTests {
    // MARK: Lifecycle

    @Test func rejectsInvalidSizes() {
        #expect(throws: TerminalEngineError.invalidSize) { try GhosttyTerminalEngine(cols: 0, rows: 24) }
        #expect(throws: TerminalEngineError.invalidSize) { try GhosttyTerminalEngine(cols: 80, rows: 0) }
        #expect(throws: TerminalEngineError.invalidSize) { try GhosttyTerminalEngine(cols: 70_000, rows: 24) }
    }

    @Test func manyEnginesAndRenderStatesFreeCleanly() throws {
        for index in 0..<64 {
            let (engine, _) = try makeEngine(cols: 20, rows: 5)
            engine.feed("engine \(index)")
            let state = try engine.makeRenderState()
            state.update()
            #expect(state.rows()[0].text == "engine \(index)")
        }
    }

    @Test func renderStateKeepsItsEngineAlive() throws {
        var engine: GhosttyTerminalEngine? = try GhosttyTerminalEngine(cols: 10, rows: 2)
        engine?.feed("alive")
        let state = try #require(engine).makeRenderState()
        engine = nil
        state.update()
        #expect(state.rows()[0].text == "alive")
    }

    @Test func engineIsReleasedWithAHandlerInstalled() throws {
        weak var released: GhosttyTerminalEngine?
        do {
            let (engine, events) = try makeEngine()
            engine.feed("x\u{07}\(esc)[6n")
            #expect(events.events.count == 2)
            released = engine
        }
        #expect(released == nil, "the engine must not retain itself through its callbacks")
    }

    // MARK: Text and styles

    @Test func plainTextReadback() throws {
        let (engine, _) = try makeEngine()
        engine.feed("hello world\r\nsecond line")
        let rows = try snapshot(engine)
        #expect(rows.count == 24)
        #expect(rows[0].cells.count == 80)
        #expect(rows[0].text == "hello world")
        #expect(rows[1].text == "second line")
        #expect(rows[2].text == "")
        #expect(rows[0].cells[0].text == "h")
        #expect(rows[0].cells[0].width == .narrow)
        #expect(rows[0].cells[0].foreground == nil)
        #expect(rows[0].cells[0].background == nil)
        #expect(rows[0].cells[0].attributes == [])
        #expect(rows[0].cells[5].text == " ", "a written space is text, not an empty cell")
        #expect(rows[0].cells[11].text == "", "never written")
    }

    @Test func sgrColorsAndStyles() throws {
        let (engine, _) = try makeEngine()
        engine.feed(
            "\(esc)[1;3;4;31;42mA\(esc)[0m"  // bold italic underline, red on green (palette)
                + "\(esc)[38;2;10;20;30;48;5;21mB\(esc)[0m"  // true-colour fg, 256-colour bg
                + "\(esc)[2;9;7;8mC\(esc)[0m"  // faint strikethrough inverse invisible
                + "\(esc)[4:3;58;2;1;2;3mD\(esc)[0m"  // curly underline with its own colour
                + "\(esc)[21mE\(esc)[0m"  // double underline
                + "\(esc)[91mF\(esc)[0m"  // bright red
                + "G")
        let state = try engine.makeRenderState()
        state.update()
        let palette = state.colors.palette
        #expect(palette.count == 256)
        let cells = state.rows()[0].cells

        #expect(cells[0].text == "A")
        #expect(cells[0].attributes == [.bold, .italic])
        #expect(cells[0].underline == .single)
        #expect(cells[0].foreground == palette[1])
        #expect(cells[0].background == palette[2])

        #expect(cells[1].foreground == TerminalColor(r: 10, g: 20, b: 30))
        #expect(cells[1].background == palette[21])
        #expect(cells[1].attributes == [])
        #expect(cells[1].underline == .none)

        #expect(cells[2].attributes == [.faint, .strikethrough, .inverse, .invisible])
        #expect(cells[2].foreground == nil, "inverse is a flag; colours are not swapped")

        #expect(cells[3].underline == .curly)
        #expect(cells[3].underlineColor == TerminalColor(r: 1, g: 2, b: 3))

        #expect(cells[4].underline == .double)
        #expect(cells[5].foreground == palette[9])

        #expect(cells[6].text == "G")
        #expect(cells[6].attributes == [])
        #expect(cells[6].foreground == nil)
        #expect(cells[6].underlineColor == nil)
    }

    @Test func erasedCellsKeepTheirBackground() throws {
        let (engine, _) = try makeEngine(cols: 10, rows: 2)
        engine.feed("\(esc)[44m\(esc)[2K")  // erase the line with a blue background
        let state = try engine.makeRenderState()
        state.update()
        let cell = state.rows()[0].cells[7]
        #expect(cell.text == "")
        #expect(cell.background == state.colors.palette[4])
    }

    // MARK: Wide characters and grapheme clusters

    @Test func wideCharactersAndEmojiClusters() throws {
        let (engine, _) = try makeEngine()
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"  // 👨‍👩‍👧
        let flag = "\u{1F1E9}\u{1F1EA}"  // 🇩🇪
        let accented = "e\u{0301}"  // é as base + combining mark
        engine.feed("\u{65E5}\u{672C}\(family)\(flag)\(accented)z")

        let cells = try snapshot(engine)[0].cells
        #expect(cells[0].text == "\u{65E5}")
        #expect(cells[0].width == .wide)
        #expect(cells[1].text == "")
        #expect(cells[1].width == .spacerTail)
        #expect(cells[2].text == "\u{672C}")
        #expect(cells[2].width == .wide)
        #expect(cells[3].width == .spacerTail)

        #expect(cells[4].text == family)
        #expect(cells[4].text.count == 1, "one grapheme cluster")
        #expect(Array(cells[4].scalars).count == 5)
        #expect(cells[4].width == .wide)
        #expect(cells[5].width == .spacerTail)

        #expect(cells[6].text == flag)
        #expect(cells[6].width == .wide)
        #expect(cells[7].width == .spacerTail)

        #expect(cells[8].text == accented)
        #expect(cells[8].width == .narrow)
        #expect(cells[9].text == "z")

        // 2 + 2 + 2 + 2 + 1 + 1 columns.
        #expect(engine.cursorPosition == TerminalPosition(column: 10, row: 0))
        #expect(try snapshot(engine)[0].text == "\u{65E5}\u{672C}\(family)\(flag)\(accented)z")
    }

    @Test func wideCharacterWrapsWithSpacerHead() throws {
        let (engine, _) = try makeEngine(cols: 5, rows: 3)
        engine.feed("abcd\u{65E5}")  // the wide character does not fit in column 4
        let rows = try snapshot(engine)
        #expect(rows[0].cells[4].width == .spacerHead)
        #expect(rows[0].wrapsToNextRow)
        #expect(rows[1].cells[0].text == "\u{65E5}")
        #expect(rows[1].cells[0].width == .wide)
    }

    // MARK: Cursor

    @Test func cursorMovementAndStyle() throws {
        let (engine, _) = try makeEngine()
        let state = try engine.makeRenderState()

        state.update()
        #expect(engine.cursorPosition == TerminalPosition(column: 0, row: 0))
        #expect(state.cursor.position == TerminalPosition(column: 0, row: 0))
        #expect(state.cursor.isVisible)
        #expect(state.cursor.style == .block)

        engine.feed("\(esc)[5;10H")  // CUP row 5, column 10 (1-based)
        #expect(engine.cursorPosition == TerminalPosition(column: 9, row: 4))
        engine.feed("\(esc)[2A\(esc)[3C")  // up 2, right 3
        #expect(engine.cursorPosition == TerminalPosition(column: 12, row: 2))
        engine.feed("\r\n")
        #expect(engine.cursorPosition == TerminalPosition(column: 0, row: 3))
        state.update()
        #expect(state.cursor.position == TerminalPosition(column: 0, row: 3))

        engine.feed("\(esc)[5 q")  // DECSCUSR: blinking bar
        state.update()
        #expect(state.cursor.style == .bar)
        #expect(state.cursor.isBlinking)

        engine.feed("\(esc)[4 q")  // steady underline
        state.update()
        #expect(state.cursor.style == .underline)
        #expect(!state.cursor.isBlinking)

        engine.feed("\(esc)[?25l")
        state.update()
        #expect(!state.cursor.isVisible)
        engine.feed("\(esc)[?25h")
        state.update()
        #expect(state.cursor.isVisible)
    }

    @Test func cursorOnWideCharacterTail() throws {
        let (engine, _) = try makeEngine()
        engine.feed("\u{65E5}\(esc)[1;2H")
        let state = try engine.makeRenderState()
        state.update()
        #expect(state.cursor.position == TerminalPosition(column: 1, row: 0))
        #expect(state.cursor.isOnWideTail)
    }

    // MARK: Dirty tracking

    @Test func dirtyTracking() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 6)
        let state = try engine.makeRenderState()

        // The first update is a full redraw.
        #expect(state.update() == .updated)
        #expect(state.dirty == .full)
        #expect(state.dirtyRowIndices() == [0, 1, 2, 3, 4, 5])
        state.markClean()
        #expect(state.dirty == .none)
        #expect(state.dirtyRowIndices() == [])

        // Nothing fed: nothing dirty.
        state.update()
        #expect(state.dirty == .none)
        #expect(state.dirtyRowIndices() == [])

        // Text on rows 0 and 3 only.
        engine.feed("top\(esc)[4;1Hfourth")
        state.update()
        #expect(state.dirty == .partial)
        #expect(state.dirtyRowIndices() == [0, 3])
        var seen: [Int: String] = [:]
        state.forEachRow(dirtyOnly: true) { row in
            #expect(row.isDirty)
            seen[row.y] = row.text
        }
        #expect(seen == [0: "top", 3: "fourth"])

        // Dirt accumulates until it is cleaned, even across updates.
        engine.feed("\(esc)[6;1Hsixth")
        state.update()
        #expect(state.dirtyRowIndices() == [0, 3, 5])

        state.markClean()
        state.update()
        #expect(state.dirty == .none)
        #expect(state.dirtyRowIndices() == [])

        // A full iteration still reports per-row dirtiness. Row 5 is dirty
        // too: the cursor left it, so it must be redrawn without the cursor.
        engine.feed("\(esc)[2;1Hx")
        state.update()
        let flags = state.rows().map(\.isDirty)
        #expect(flags == [false, true, false, false, false, true])
    }

    @Test func twoRenderStatesTrackDirtIndependentlyOfTheEngine() throws {
        // The terminal's own dirty flags are consumed by an update. A second
        // render state must still see the content (it starts with a full
        // redraw), which is what a renderer recreated after backgrounding does.
        let (engine, _) = try makeEngine(cols: 10, rows: 2)
        engine.feed("abc")
        let first = try engine.makeRenderState()
        first.update()
        first.markClean()
        let second = try engine.makeRenderState()
        second.update()
        #expect(second.dirty == .full)
        #expect(second.rows()[0].text == "abc")
    }

    // MARK: Resize

    @Test func resizeReflowsSoftWrappedLines() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 6)
        engine.feed("0123456789abcdefghijKLMNOPQRST\r\nshort")
        var rows = try snapshot(engine)
        #expect(rows[0].text == "0123456789abcdefghij")
        #expect(rows[0].wrapsToNextRow)
        #expect(rows[1].text == "KLMNOPQRST")
        #expect(!rows[1].wrapsToNextRow)
        #expect(rows[2].text == "short")

        try engine.resize(cols: 40, rows: 6, cellWidthPx: 8, cellHeightPx: 16)
        #expect(engine.size == TerminalSize(cols: 40, rows: 6))
        rows = try snapshot(engine)
        #expect(rows[0].cells.count == 40)
        #expect(rows[0].text == "0123456789abcdefghijKLMNOPQRST")
        #expect(!rows[0].wrapsToNextRow)
        #expect(rows[1].text == "short")

        try engine.resize(cols: 10, rows: 6, cellWidthPx: 8, cellHeightPx: 16)
        rows = try snapshot(engine)
        #expect(rows.map(\.text).prefix(4) == ["0123456789", "abcdefghij", "KLMNOPQRST", "short"])
        #expect(rows[0].wrapsToNextRow)
        #expect(rows[1].wrapsToNextRow)
        #expect(!rows[2].wrapsToNextRow)
    }

    @Test func resizeIsAFullRedrawAndRejectsZero() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 6)
        let state = try engine.makeRenderState()
        state.update()
        state.markClean()

        try engine.resize(cols: 30, rows: 8, cellWidthPx: 9, cellHeightPx: 18)
        state.update()
        #expect(state.dirty == .full)
        #expect(state.size == TerminalSize(cols: 30, rows: 8))
        #expect(state.rows().count == 8)

        #expect(throws: TerminalEngineError.invalidSize) {
            try engine.resize(cols: 0, rows: 8, cellWidthPx: 9, cellHeightPx: 18)
        }
        #expect(engine.size == TerminalSize(cols: 30, rows: 8))
    }

    @Test func sizeQueriesUseTheResizedGeometry() throws {
        let (engine, events) = try makeEngine(cols: 20, rows: 6)
        try engine.resize(cols: 30, rows: 8, cellWidthPx: 9, cellHeightPx: 18)
        events.clear()
        engine.feed("\(esc)[18t")  // text area in characters
        #expect(events.ptyText == "\(esc)[8;8;30t")
        events.clear()
        engine.feed("\(esc)[14t")  // text area in pixels: height;width
        #expect(events.ptyText == "\(esc)[4;144;270t")
    }

    // MARK: Alternate screen

    @Test func alternateScreenEnterAndExit() throws {
        let (engine, _) = try makeEngine()
        engine.feed("primary content")
        #expect(!engine.modes.alternateScreen)

        engine.feed("\(esc)[?1049h")
        #expect(engine.modes.alternateScreen)
        #expect(try snapshot(engine)[0].text == "")
        engine.feed("\(esc)[Halt content")
        #expect(try snapshot(engine)[0].text == "alt content")

        engine.feed("\(esc)[?1049l")
        #expect(!engine.modes.alternateScreen)
        #expect(try snapshot(engine)[0].text == "primary content")
        #expect(engine.cursorPosition == TerminalPosition(column: 15, row: 0), "cursor restored")
    }

    // MARK: Scrollback

    @Test func scrollbackViewportScrolling() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 5)
        for index in 0..<50 { engine.feed("line\(index)\r\n") }

        // 50 lines plus the empty line the cursor is on.
        var bar = engine.scrollbar
        #expect(bar == TerminalScrollbar(totalRows: 51, offset: 46, visibleRows: 5))
        #expect(bar.isAtBottom)
        #expect(try snapshot(engine).map(\.text) == ["line46", "line47", "line48", "line49", ""])

        let state = try engine.makeRenderState()
        state.update()
        state.markClean()

        engine.scrollViewport(byRows: -10)
        bar = engine.scrollbar
        #expect(bar.offset == 36)
        #expect(!bar.isAtBottom)
        state.update()
        #expect(state.dirty == .full, "scrolling redraws everything")
        #expect(state.rows().map(\.text) == ["line36", "line37", "line38", "line39", "line40"])
        #expect(state.cursor.position == nil, "the cursor is below the viewport")

        engine.scrollViewport(byRows: 3)
        #expect(engine.scrollbar.offset == 39)

        engine.scrollViewport(byRows: -1000)  // clamped
        #expect(engine.scrollbar.offset == 0)
        #expect(try snapshot(engine)[0].text == "line0")

        engine.scrollViewportToBottom()
        #expect(engine.scrollbar.isAtBottom)
        #expect(try snapshot(engine)[3].text == "line49")

        engine.scrollViewportToTop()
        #expect(engine.scrollbar.offset == 0)
        engine.scrollViewport(byRows: 1000)  // clamped at the live screen
        #expect(engine.scrollbar.isAtBottom)
    }

    @Test func scrollbackCanBeDisabled() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 5, scrollbackLimit: 0)
        for index in 0..<50 { engine.feed("line\(index)\r\n") }
        #expect(engine.scrollbar == TerminalScrollbar(totalRows: 5, offset: 0, visibleRows: 5))
        engine.scrollViewport(byRows: -10)
        #expect(try snapshot(engine)[0].text == "line46")
    }

    @Test func scrollbackLimitBoundsHistory() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 5, scrollbackLimit: 100)
        for index in 0..<20_000 { engine.feed("line\(index)\r\n") }
        let total = engine.scrollbar.totalRows
        // libghostty prunes whole pages, so the bound is approximate.
        #expect(total >= 100)
        #expect(total < 5_000)
    }

    @Test func alternateScreenHasNoScrollback() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 5)
        engine.feed("\(esc)[?1049h")
        for index in 0..<50 { engine.feed("line\(index)\r\n") }
        #expect(engine.scrollbar.totalRows == 5)
    }

    // MARK: Theme

    @Test func themeColorsAndPalette() throws {
        let (engine, _) = try makeEngine()
        let state = try engine.makeRenderState()
        state.update()
        // libghostty's defaults when nothing is set.
        #expect(state.colors.foreground == TerminalColor(rgb: 0xFFFFFF))
        #expect(state.colors.background == TerminalColor(rgb: 0x000000))
        #expect(state.colors.cursor == nil)
        state.markClean()

        engine.setDefaultColors(
            foreground: TerminalColor(rgb: 0x112233), background: TerminalColor(rgb: 0x445566),
            cursor: TerminalColor(rgb: 0x778899))
        var palette = (0..<256).map { TerminalColor(r: UInt8($0), g: 0, b: UInt8(255 - $0)) }
        palette[1] = TerminalColor(rgb: 0xAA0000)
        try engine.setPalette(palette)
        engine.feed("\(esc)[31mR")

        state.update()
        #expect(state.dirty == .full, "a colour change redraws everything")
        #expect(state.colors.foreground == TerminalColor(rgb: 0x112233))
        #expect(state.colors.background == TerminalColor(rgb: 0x445566))
        #expect(state.colors.cursor == TerminalColor(rgb: 0x778899))
        #expect(state.colors.palette == palette)
        #expect(state.rows()[0].cells[0].foreground == TerminalColor(rgb: 0xAA0000))

        #expect(throws: TerminalEngineError.invalidValue) { try engine.setPalette([TerminalColor(rgb: 0)]) }

        try engine.setPalette(nil)
        engine.setDefaultColors(
            foreground: TerminalColor(rgb: 0xEEEEEE), background: TerminalColor(rgb: 0x101010), cursor: nil)
        state.update()
        #expect(state.colors.foreground == TerminalColor(rgb: 0xEEEEEE))
        #expect(state.colors.background == TerminalColor(rgb: 0x101010))
        #expect(state.colors.cursor == nil)
        #expect(state.colors.palette != palette)
        #expect(state.colors.palette[1] == TerminalColor(r: 204, g: 102, b: 102), "built-in palette red")
    }

    // MARK: Hyperlinks and text extraction

    @Test func osc8HyperlinkLookup() throws {
        let (engine, _) = try makeEngine()
        engine.feed("\(esc)]8;;https://example.com/a?b=c\(esc)\\link\(esc)]8;;\(esc)\\ plain")
        let cells = try snapshot(engine)[0].cells
        #expect(cells[0].hasHyperlink)
        #expect(cells[3].hasHyperlink)
        #expect(!cells[4].hasHyperlink)
        #expect(!cells[5].hasHyperlink)

        #expect(engine.hyperlinkURI(atViewportColumn: 0, row: 0) == "https://example.com/a?b=c")
        #expect(engine.hyperlinkURI(atViewportColumn: 3, row: 0) == "https://example.com/a?b=c")
        #expect(engine.hyperlinkURI(atViewportColumn: 4, row: 0) == nil)
        #expect(engine.hyperlinkURI(atViewportColumn: 0, row: 1) == nil)
        #expect(engine.hyperlinkURI(atViewportColumn: -1, row: 0) == nil)
        #expect(engine.hyperlinkURI(atViewportColumn: 80, row: 0) == nil)
        #expect(engine.hyperlinkURI(atViewportColumn: 0, row: 24) == nil)
    }

    @Test func hyperlinkLookupFollowsTheViewport() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 5)
        engine.feed("\(esc)]8;;https://old.example\(esc)\\old\(esc)]8;;\(esc)\\\r\n")
        for index in 0..<20 { engine.feed("line\(index)\r\n") }
        #expect(engine.hyperlinkURI(atViewportColumn: 0, row: 0) == nil)
        engine.scrollViewportToTop()
        #expect(engine.hyperlinkURI(atViewportColumn: 0, row: 0) == "https://old.example")
    }

    @Test func textExtractionForRowRange() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 4)
        engine.feed("see https://exam\u{65E5}.jp/x for more\r\n  indented")
        let rows = engine.text(inViewportRows: 0..<10)  // clamped to the viewport
        #expect(rows.count == 4)

        #expect(rows[0].row == 0)
        #expect(rows[0].text == "see https://exam\u{65E5}.j")
        #expect(rows[0].wrapsToNextRow)
        // The wide character occupies columns 16 and 17 and is one Character.
        #expect(rows[0].columns == Array(0...16) + [18, 19])
        #expect(rows[0].columns.count == rows[0].text.count)

        #expect(rows[1].text == "p/x for more")
        #expect(!rows[1].wrapsToNextRow)
        #expect(rows[2].text == "  indented")
        #expect(rows[2].columns == Array(0..<10))
        #expect(rows[3].text == "")
        #expect(rows[3].columns == [])

        #expect(engine.text(inViewportRows: 1..<2).map(\.text) == ["p/x for more"])
        #expect(engine.text(inViewportRows: 7..<9).isEmpty)
    }
}
