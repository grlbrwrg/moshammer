import TerminalCore
import Testing

/// The engine's local selection against the real libghostty-vt (ADR 0016).
@Suite struct EngineSelectionTests {
    private func point(_ column: Int, _ row: Int) -> SelectionPoint { SelectionPoint(column: column, row: row) }
    private func range(_ a: (Int, Int), _ b: (Int, Int)) -> TerminalSelection {
        TerminalSelection(point(a.0, a.1), point(b.0, b.1))
    }

    /// Selects the word at a cell and returns its text.
    private func word(_ engine: GhosttyTerminalEngine, _ column: Int, _ row: Int = 0) -> String? {
        engine.selectWord(atViewportColumn: column, row: row) ? engine.selectedText() : nil
    }

    // MARK: Words

    @Test func selectsTheWordUnderACell() throws {
        let (engine, _) = try makeEngine(cols: 40, rows: 5)
        engine.feed("hello brave world")
        #expect(engine.selection == nil)
        #expect(engine.selectedText() == nil)
        #expect(engine.selectWord(atViewportColumn: 7, row: 0))
        #expect(engine.selection == range((6, 0), (10, 0)))
        #expect(engine.selectedText() == "brave")
        // First and last cell of a word.
        #expect(word(engine, 0) == "hello")
        #expect(word(engine, 16) == "world")
    }

    @Test func aBlankCellSelectsNothingAndKeepsTheSelection() throws {
        let (engine, _) = try makeEngine(cols: 40, rows: 5)
        engine.feed("hello")
        #expect(engine.selectWord(atViewportColumn: 1, row: 0))
        #expect(!engine.selectWord(atViewportColumn: 20, row: 0), "never written")
        #expect(!engine.selectWord(atViewportColumn: 3, row: 3))
        #expect(!engine.selectWord(atViewportColumn: 99, row: 0), "outside the grid")
        #expect(!engine.selectWord(atViewportColumn: 0, row: -1))
        #expect(engine.selectedText() == "hello")
    }

    @Test func pathsAndIdentifiersAreOneWord() throws {
        let (engine, _) = try makeEngine(cols: 80, rows: 5)
        engine.feed("cat /home/user/file.txt foo-bar_baz ~/.config/x.toml v1.2.3 a=b user@host 50%")
        #expect(word(engine, 6) == "/home/user/file.txt")
        #expect(word(engine, 26) == "foo-bar_baz")
        #expect(word(engine, 38) == "~/.config/x.toml")
        #expect(word(engine, 54) == "v1.2.3")
        #expect(word(engine, 60) == "a=b")
        #expect(word(engine, 66) == "user@host")
        #expect(word(engine, 74) == "50%")
    }

    @Test func punctuationThatEndsAWord() throws {
        let (engine, _) = try makeEngine(cols: 80, rows: 5)
        // Quotes, brackets, colon, semicolon, comma, pipe and dollar are boundaries.
        engine.feed("say \"quoted\" (paren) [idx] {x} a,b a;b a|b $HOME 'q' `tick` <tag>")
        #expect(word(engine, 6) == "quoted")
        #expect(word(engine, 15) == "paren")
        #expect(word(engine, 22) == "idx")
        #expect(word(engine, 28) == "x")
        #expect(word(engine, 31) == "a")
        #expect(word(engine, 33) == "b")
        #expect(word(engine, 35) == "a")
        #expect(word(engine, 37) == "b")
        #expect(word(engine, 39) == "a")
        #expect(word(engine, 41) == "b")
        #expect(word(engine, 44) == "HOME")
        #expect(word(engine, 50) == "q")
        #expect(word(engine, 54) == "tick")
        #expect(word(engine, 61) == "tag")
    }

    /// A colon ends a word, so a URL is not one word: the app selects links through the link
    /// detector instead (long press on a link → "Select text").
    @Test func aURLIsSplitAtItsColon() throws {
        let (engine, _) = try makeEngine(cols: 80, rows: 5)
        engine.feed("see https://example.com/a/b?x=1#frag and src/main.swift:12:5")
        #expect(word(engine, 5) == "https")
        #expect(word(engine, 14) == "//example.com/a/b?x=1#frag")
        #expect(word(engine, 44) == "src/main.swift")
        #expect(word(engine, 56) == "12")
    }

    /// Boundary characters form runs of their own, blanks included. The app therefore does
    /// not start a selection from a long press on a blank or a space (ADR 0016).
    @Test func aRunOfBoundaryCharactersIsSelectedTogether() throws {
        let (engine, _) = try makeEngine(cols: 40, rows: 5)
        engine.feed("a ((x")
        #expect(engine.selectWord(atViewportColumn: 2, row: 0))
        #expect(engine.selection == range((1, 0), (3, 0)))
        #expect(engine.selectedText() == " ((")
    }

    @Test func aWordContinuesOverASoftWrapButNotOverAHardLineEnd() throws {
        let (engine, _) = try makeEngine(cols: 10, rows: 5)
        engine.feed("0123456789abcde\r\nfghij")
        #expect(engine.selectWord(atViewportColumn: 2, row: 1))
        #expect(engine.selection == range((0, 0), (4, 1)))
        #expect(engine.selectedText() == "0123456789abcde")
        #expect(word(engine, 1, 2) == "fghij")
    }

    @Test func boxDrawingBarsEndAWordSoZellijPanesDoNotRunTogether() throws {
        let (engine, _) = try makeEngine(cols: 40, rows: 5)
        engine.feed("│left pane│right pane│")
        #expect(word(engine, 2) == "left")
        #expect(word(engine, 12) == "right")
    }

    // MARK: Wide characters

    @Test func wideCharactersAndEmojiAreSelectedWhole() throws {
        let (engine, _) = try makeEngine(cols: 40, rows: 5)
        // Columns: a=0, 日=1-2, 本=3-4, space=5, 👍=6-7, space=8, b=9
        engine.feed("a日本 👍 b")
        #expect(engine.selectWord(atViewportColumn: 2, row: 0), "the right half of 日")
        #expect(engine.selection == range((0, 0), (4, 0)), "both halves of 本 are covered")
        #expect(engine.selectedText() == "a日本")
        #expect(engine.selectWord(atViewportColumn: 7, row: 0), "the right half of the emoji")
        #expect(engine.selection == range((6, 0), (7, 0)))
        #expect(engine.selectedText() == "👍")
    }

    @Test func aRangeThatCutsAWideCharacterTakesItWhole() throws {
        let (engine, _) = try makeEngine(cols: 40, rows: 5)
        engine.feed("a日本b")
        // From the right half of 日 to the left half of 本.
        #expect(engine.setSelection(range((2, 0), (3, 0))))
        #expect(engine.selection == range((1, 0), (4, 0)))
        #expect(engine.selectedText() == "日本")
        // Ending on a right half.
        #expect(engine.setSelection(range((0, 0), (2, 0))))
        #expect(engine.selection == range((0, 0), (2, 0)))
        #expect(engine.selectedText() == "a日")
    }

    @Test func graphemeClustersAreSelectedWhole() throws {
        let (engine, _) = try makeEngine(cols: 40, rows: 5)
        // A ZWJ family and a flag: one two-column cell each (mode 2027).
        engine.feed("x 👨‍👩‍👧 🇩🇪 y")
        #expect(engine.setSelection(range((2, 0), (6, 0))))
        #expect(engine.selectedText() == "👨‍👩‍👧 🇩🇪")
    }

    // MARK: Rows, wraps, trimming

    @Test func softWrapsJoinAndHardLineEndsAreNewlines() throws {
        let (engine, _) = try makeEngine(cols: 10, rows: 6)
        engine.feed("aaaaaaaaaabbbbb\r\nccc\r\nddd")
        #expect(engine.setSelection(range((0, 0), (2, 3))))
        #expect(engine.selectedText() == "aaaaaaaaaabbbbb\nccc\nddd")
        // Starting and ending in the middle of rows.
        #expect(engine.setSelection(range((8, 0), (1, 2))))
        #expect(engine.selectedText() == "aabbbbb\ncc")
    }

    @Test func trailingBlanksOfARowAreTrimmed() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 6)
        // The first line ends in written spaces, the second in unwritten cells.
        engine.feed("one   \r\ntwo\r\n\r\nfour")
        #expect(engine.setSelection(range((0, 0), (19, 3))))
        #expect(engine.selectedText() == "one\ntwo\n\nfour")
    }

    @Test func aSelectionOfBlankCellsIsEmptyText() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 6)
        engine.feed("text")
        #expect(engine.setSelection(range((0, 3), (10, 4))))
        #expect(engine.selection == range((0, 3), (10, 4)))
        #expect(engine.selectedText() == "")
    }

    @Test func blanksInsideARowAreSpaces() throws {
        let (engine, _) = try makeEngine(cols: 30, rows: 4)
        engine.feed("left\(esc)[1;20Hright")
        #expect(engine.setSelection(range((0, 0), (29, 0))))
        #expect(engine.selectedText() == "left               right")
    }

    @Test func selectingTheWholeViewport() throws {
        let (engine, _) = try makeEngine(cols: 12, rows: 4)
        engine.feed("$ ls\r\nfile-a  file-b\r\n$ ")
        #expect(engine.setSelection(range((0, 0), (11, 3))))
        #expect(engine.selection == range((0, 0), (11, 3)))
        // "file-a  file-b" wrapped at 12 columns: joined again.
        #expect(engine.selectedText() == "$ ls\nfile-a  file-b\n$")
    }

    @Test func aRangeIsClampedToTheGridAndTheScreen() throws {
        let (engine, _) = try makeEngine(cols: 10, rows: 3)
        engine.feed("abc\r\ndef\r\nghi")
        #expect(engine.setSelection(range((-5, -7), (99, 99))))
        #expect(engine.selection == range((0, 0), (9, 2)))
        #expect(engine.selectedText() == "abc\ndef\nghi")
    }

    // MARK: Line

    @Test func selectLineTakesTheWholeWrappedLineWithoutItsBlanks() throws {
        let (engine, _) = try makeEngine(cols: 10, rows: 6)
        engine.feed("  indented line that wraps  \r\nnext")
        #expect(engine.selectWord(atViewportColumn: 2, row: 1))
        #expect(engine.selectLineOfSelection())
        #expect(engine.selectedText() == "indented line that wraps")
        #expect(engine.selection?.start == point(2, 0))
        #expect(engine.selection?.end.row == 2)
    }

    @Test func selectLineNeedsASelection() throws {
        let (engine, _) = try makeEngine(cols: 10, rows: 6)
        engine.feed("text")
        #expect(!engine.selectLineOfSelection())
    }

    // MARK: Extending and moving

    @Test func extendingGrowsFromTheWordAndShrinksBackToIt() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 5)
        engine.feed("alpha beta gamma\r\ndelta epsilon")
        #expect(engine.selectWord(atViewportColumn: 7, row: 0))  // beta: 6...9
        #expect(engine.extendSelection(toViewportColumn: 13, row: 0))
        #expect(engine.selectedText() == "beta gam")
        #expect(engine.extendSelection(toViewportColumn: 2, row: 1))
        #expect(engine.selectedText() == "beta gamma\ndel")
        // Back before the word: the word stays, the selection now reaches to the left.
        #expect(engine.extendSelection(toViewportColumn: 2, row: 0))
        #expect(engine.selectedText() == "pha beta")
        // Inside the word: just the word again.
        #expect(engine.extendSelection(toViewportColumn: 8, row: 0))
        #expect(engine.selectedText() == "beta")
    }

    @Test func extendingNeedsASelection() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 5)
        engine.feed("alpha")
        #expect(!engine.extendSelection(toViewportColumn: 3, row: 0))
        #expect(engine.moveSelection(.end, toViewportColumn: 3, row: 0) == nil)
    }

    @Test func movingAnEndAndSwappingThem() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 5)
        engine.feed("alpha beta gamma")
        #expect(engine.selectWord(atViewportColumn: 7, row: 0))
        #expect(engine.moveSelection(.end, toViewportColumn: 13, row: 0) == .end)
        #expect(engine.selectedText() == "beta gam")
        #expect(engine.moveSelection(.start, toViewportColumn: 0, row: 0) == .start)
        #expect(engine.selectedText() == "alpha beta gam")
        // The start dragged past the end: the old end is the new start.
        #expect(engine.moveSelection(.start, toViewportColumn: 15, row: 0) == .end)
        #expect(engine.selection == range((13, 0), (15, 0)))
        #expect(engine.selectedText() == "mma")
        // And the end dragged before the start.
        #expect(engine.moveSelection(.end, toViewportColumn: 6, row: 0) == .start)
        #expect(engine.selectedText() == "beta gam")
    }

    @Test func aLongPressDragAfterAHandleDragStartsFromTheHandles() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 5)
        engine.feed("alpha beta gamma")
        #expect(engine.selectWord(atViewportColumn: 7, row: 0))
        #expect(engine.moveSelection(.end, toViewportColumn: 13, row: 0) == .end)
        #expect(engine.extendSelection(toViewportColumn: 0, row: 0))
        #expect(engine.selectedText() == "alpha beta gam")
    }

    // MARK: Output while selected

    @Test func theSelectionFollowsItsTextWhenOutputScrollsThePrimaryScreen() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 4)
        engine.feed("first\r\nsecond target\r\nthird")
        #expect(engine.selectWord(atViewportColumn: 9, row: 1))
        #expect(engine.selection == range((7, 1), (12, 1)))
        // Two more lines: the screen scrolls by one row.
        engine.feed("\r\nfourth\r\nfifth")
        #expect(engine.selection == range((7, 0), (12, 0)))
        #expect(engine.selectedText() == "target")
        // And out of the viewport, into the scrollback: still selected.
        engine.feed("\r\nsixth\r\nseventh\r\neighth")
        #expect(engine.selection == range((7, -3), (12, -3)))
        #expect(engine.selectedText() == "target")
        // Scrolling the viewport back shows it again.
        engine.scrollViewport(byRows: -3)
        #expect(engine.selection == range((7, 0), (12, 0)))
        engine.scrollViewportToTop()
        #expect(engine.selection == range((7, 1), (12, 1)))
        #expect(engine.selectedText() == "target")
    }

    @Test func aHandleCanBeMovedWhileTheOtherEndIsScrolledOutOfView() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 3)
        engine.feed("one\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix")
        engine.scrollViewportToTop()
        #expect(engine.selectWord(atViewportColumn: 0, row: 1))  // "two"
        engine.scrollViewportToBottom()
        #expect(engine.selection?.start.row == -2)
        #expect(engine.moveSelection(.end, toViewportColumn: 2, row: 2) == .end)
        #expect(engine.selectedText() == "two\nthree\nfour\nfive\nsix")
    }

    @Test func theSelectionEndsWhenItsTextLeavesTheScrollback() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 4, scrollbackLimit: 0)
        engine.feed("target\r\nb\r\nc\r\nd")
        #expect(engine.selectWord(atViewportColumn: 1, row: 0))
        engine.feed("\r\ne\r\nf\r\ng\r\nh\r\ni")
        #expect(engine.selection == nil)
        #expect(engine.selectedText() == nil)
    }

    @Test func inPlaceRepaintsKeepTheSelectionOnItsCells() throws {
        let (engine, _) = try makeEngine(cols: 30, rows: 5)
        engine.feed("\(esc)[?1049h\(esc)[2J\(esc)[H")
        engine.feed("\(esc)[2;3Hstatus: working\(esc)[4;1H⠋ Thinking…")
        #expect(engine.selectWord(atViewportColumn: 11, row: 1))
        #expect(engine.selectedText() == "working")
        let selected = engine.selection
        // A spinner elsewhere on the screen, frame after frame: nothing changes.
        for frame in ["⠙", "⠹", "⠸", "⠼"] {
            engine.feed("\(esc)[4;1H\(frame) Thinking…")
            #expect(engine.selection == selected)
            #expect(engine.selectedText() == "working")
        }
        // The selected cells themselves are rewritten: the range stays, the text is what
        // the cells show now.
        engine.feed("\(esc)[2;3Hstatus: stopped")
        #expect(engine.selection == selected)
        #expect(engine.selectedText() == "stopped")
        // A line erased under the selection: still there, now blank.
        engine.feed("\(esc)[2;1H\(esc)[2K")
        #expect(engine.selection == selected)
        #expect(engine.selectedText() == "")
    }

    @Test func aFullRepaintOfTheAlternateScreenKeepsTheRange() throws {
        let (engine, _) = try makeEngine(cols: 30, rows: 5)
        engine.feed("\(esc)[?1049h\(esc)[H")
        engine.feed("line one\r\nline two\r\nline three")
        #expect(engine.setSelection(range((5, 0), (7, 1))))
        #expect(engine.selectedText() == "one\nline two")
        let selected = engine.selection
        // Zellij repaints with cursor addressing; some programs clear first.
        engine.feed("\(esc)[H\(esc)[2J\(esc)[1;1HLINE ONE\(esc)[2;1HLINE TWO\(esc)[3;1HLINE THREE")
        #expect(engine.selection == selected)
        #expect(engine.selectedText() == "ONE\nLINE TWO")
    }

    @Test func scrollingInsideTheAlternateScreenMovesTheSelectionWithItsRow() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 4)
        engine.feed("\(esc)[?1049h\(esc)[H")
        engine.feed("a\r\ntarget\r\nc\r\nd")
        #expect(engine.selectWord(atViewportColumn: 1, row: 1))
        // A line feed on the last row scrolls the alternate screen (no scrollback there).
        engine.feed("\r\ne")
        #expect(engine.selection == range((0, 0), (5, 0)))
        #expect(engine.selectedText() == "target")
        engine.feed("\r\nf")
        #expect(engine.selection == nil, "its row left the screen")
        #expect(engine.selectedText() == nil)
    }

    @Test func aSelectionWhoseFirstRowsLeftTheAlternateScreenStartsAtTheTop() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 4)
        engine.feed("\(esc)[?1049h\(esc)[H")
        engine.feed("one\r\ntwo\r\nthree\r\nfour")
        #expect(engine.setSelection(range((1, 0), (3, 2))))
        #expect(engine.selectedText() == "ne\ntwo\nthre")
        engine.feed("\r\nfive")
        #expect(engine.selection == range((0, 0), (3, 1)))
        #expect(engine.selectedText() == "two\nthre")
        engine.feed("\r\nsix")
        #expect(engine.selection == range((0, 0), (3, 0)))
        #expect(engine.selectedText() == "thre")
        engine.feed("\r\nseven")
        #expect(engine.selection == nil)
    }

    @Test func aOneCellSelectionInTheFirstColumnAlsoEndsWithItsRow() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 3)
        engine.feed("\(esc)[?1049h\(esc)[H")
        engine.feed("x a\r\nb\r\nc")
        #expect(engine.selectWord(atViewportColumn: 0, row: 0))
        #expect(engine.selection == range((0, 0), (0, 0)))
        engine.feed("\r\nd")
        #expect(engine.selection == nil)
    }

    @Test func switchingScreensEndsTheSelection() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 4)
        engine.feed("primary text")
        #expect(engine.selectWord(atViewportColumn: 1, row: 0))
        engine.feed("\(esc)[?1049h")
        #expect(engine.selection == nil)
        engine.feed("\(esc)[Halternate text")
        #expect(engine.selectWord(atViewportColumn: 1, row: 0))
        #expect(engine.selectedText() == "alternate")
        engine.feed("\(esc)[?1049l")
        #expect(engine.selection == nil)
        #expect(engine.selectedText() == nil)
        // Not resurrected by coming back.
        engine.feed("\(esc)[?1049h")
        #expect(engine.selection == nil)
    }

    // MARK: Resize, clear

    @Test func aResizeThatChangesTheGridEndsTheSelection() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 4)
        engine.feed("hello world")
        #expect(engine.selectWord(atViewportColumn: 1, row: 0))
        // The same grid (only the cell size in pixels): kept.
        try engine.resize(cols: 20, rows: 4, cellWidthPx: 9, cellHeightPx: 18)
        #expect(engine.selectedText() == "hello")
        try engine.resize(cols: 10, rows: 4, cellWidthPx: 9, cellHeightPx: 18)
        #expect(engine.selection == nil)
        // A new selection works on the new grid.
        #expect(engine.selectWord(atViewportColumn: 1, row: 0))
        #expect(engine.selectedText() == "hello")
    }

    @Test func clearingAndSelectingAgain() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 4)
        engine.feed("hello world")
        #expect(engine.selectWord(atViewportColumn: 1, row: 0))
        engine.clearSelection()
        #expect(engine.selection == nil)
        #expect(engine.selectedText() == nil)
        #expect(!engine.extendSelection(toViewportColumn: 8, row: 0))
        #expect(engine.selectWord(atViewportColumn: 8, row: 0))
        #expect(engine.selectedText() == "world")
    }

    // MARK: The render state

    /// The reason the selection is not the terminal's own: selecting must not make the
    /// renderer redraw rows.
    @Test func selectingDoesNotDirtyTheRenderState() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 4)
        engine.feed("hello world")
        let state = try engine.makeRenderState()
        state.update(honoringRenderHold: false)
        state.markClean()
        #expect(engine.selectWord(atViewportColumn: 1, row: 0))
        #expect(engine.moveSelection(.end, toViewportColumn: 8, row: 0) == .end)
        #expect(engine.extendSelection(toViewportColumn: 10, row: 0))
        _ = engine.selectedText()
        engine.clearSelection()
        state.update(honoringRenderHold: false)
        #expect(state.dirty == .none)
    }

    @Test func manyEnginesWithSelectionsFreeCleanly() throws {
        for _ in 0..<32 {
            let (engine, _) = try makeEngine(cols: 20, rows: 4)
            engine.feed("hello world")
            #expect(engine.selectWord(atViewportColumn: 1, row: 0))
            #expect(engine.extendSelection(toViewportColumn: 8, row: 0))
        }
    }
}
