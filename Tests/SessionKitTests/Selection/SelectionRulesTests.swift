import MoshammerConfig
import SessionKit
import TerminalCore
import Testing

@Suite struct SelectionRulesTests {
    private func row(_ index: Int, _ text: String, wraps: Bool = false, columns: [Int]? = nil) -> TerminalTextRow {
        TerminalTextRow(row: index, text: text, columns: columns ?? Array(0..<text.count), wrapsToNextRow: wraps)
    }

    // MARK: Long press

    @Test func aLongPressOnTextSelectsWhateverTheGestureMapSays() {
        #expect(SelectionRules.longPress(onText: true, hasMappedAction: false, isSelecting: false) == .selectWord)
        #expect(SelectionRules.longPress(onText: true, hasMappedAction: true, isSelecting: false) == .selectWord)
        #expect(SelectionRules.longPress(onText: true, hasMappedAction: true, isSelecting: true) == .selectWord)
    }

    @Test func aLongPressOnAnEmptyCellRunsTheMappedAction() {
        #expect(SelectionRules.longPress(onText: false, hasMappedAction: true, isSelecting: false) == .mappedAction)
        #expect(SelectionRules.longPress(onText: false, hasMappedAction: false, isSelecting: false) == .nothing)
    }

    @Test func whileSelectingALongPressNeverRunsTheMappedAction() {
        #expect(SelectionRules.longPress(onText: false, hasMappedAction: true, isSelecting: true) == .nothing)
    }

    @Test func textCellsAreCharactersThatAreNotWhitespace() {
        let line = row(0, "ls  -la")
        #expect(SelectionRules.hasText(atColumn: 0, in: line))
        #expect(SelectionRules.hasText(atColumn: 1, in: line))
        #expect(!SelectionRules.hasText(atColumn: 2, in: line), "a space")
        #expect(SelectionRules.hasText(atColumn: 4, in: line))
        #expect(SelectionRules.hasText(atColumn: 6, in: line))
        #expect(!SelectionRules.hasText(atColumn: 7, in: line), "past the end of the row's text")
        #expect(!SelectionRules.hasText(atColumn: 40, in: line))
        #expect(!SelectionRules.hasText(atColumn: 0, in: nil))
        #expect(!SelectionRules.hasText(atColumn: 0, in: row(3, "")))
    }

    @Test func theRightHalfOfAWideCharacterIsItsCharacter() {
        // a=0, 日=1-2, 本=3-4, b=5
        let line = row(0, "a日本b", columns: [0, 1, 3, 5])
        #expect(SelectionRules.hasText(atColumn: 1, in: line))
        #expect(SelectionRules.hasText(atColumn: 2, in: line))
        #expect(SelectionRules.hasText(atColumn: 4, in: line))
        #expect(SelectionRules.hasText(atColumn: 5, in: line))
        #expect(!SelectionRules.hasText(atColumn: 6, in: line))
        // A narrow character followed by an empty cell is not wide.
        let narrow = row(0, "ab")
        #expect(!SelectionRules.hasText(atColumn: 2, in: narrow))
    }

    // MARK: Gestures

    @Test func aSelectionSuppressesGestureMapActionsButNotScrollingOrTaps() {
        let origin = GesturePoint.zero
        #expect(SelectionRules.suppresses(.swipe(.left, fingers: 1)))
        #expect(SelectionRules.suppresses(.swipe(.right, fingers: 2)))
        #expect(SelectionRules.suppresses(.doubleTap(origin)))
        #expect(SelectionRules.suppresses(.twoFingerTap(origin)))
        #expect(!SelectionRules.suppresses(.tap(origin)))
        #expect(!SelectionRules.suppresses(.longPress(origin)))
        #expect(!SelectionRules.suppresses(.scrollBegan(location: origin, timestamp: 0)))
        #expect(!SelectionRules.suppresses(.scrollChanged(deltaY: 4, timestamp: 0)))
        #expect(!SelectionRules.suppresses(.scrollEnded))
    }

    // MARK: Auto-scroll

    @Test func dragsAtAnEdgeScrollTheLocalScrollbackOnly() {
        let middle = TerminalScrollbar(totalRows: 100, offset: 40, visibleRows: 20)
        #expect(SelectionRules.autoScrollStep(edge: -1, mode: .scrollback, scrollbar: middle) == -1)
        #expect(SelectionRules.autoScrollStep(edge: 1, mode: .scrollback, scrollbar: middle) == 1)
        #expect(SelectionRules.autoScrollStep(edge: 0, mode: .scrollback, scrollbar: middle) == 0)
        // The remote program scrolls in the other modes: a selection drag sends nothing.
        #expect(SelectionRules.autoScrollStep(edge: -1, mode: .wheel, scrollbar: middle) == 0)
        let keys = TerminalScrollMode.keys(up: .key(KeyEvent(.pageUp)), down: .key(KeyEvent(.pageDown)))
        #expect(SelectionRules.autoScrollStep(edge: 1, mode: keys, scrollbar: middle) == 0)
    }

    @Test func autoScrollStopsAtTheEndsAndWithoutScrollback() {
        let top = TerminalScrollbar(totalRows: 100, offset: 0, visibleRows: 20)
        #expect(SelectionRules.autoScrollStep(edge: -1, mode: .scrollback, scrollbar: top) == 0)
        #expect(SelectionRules.autoScrollStep(edge: 1, mode: .scrollback, scrollbar: top) == 1)
        let bottom = TerminalScrollbar(totalRows: 100, offset: 80, visibleRows: 20)
        #expect(SelectionRules.autoScrollStep(edge: 1, mode: .scrollback, scrollbar: bottom) == 0)
        #expect(SelectionRules.autoScrollStep(edge: -1, mode: .scrollback, scrollbar: bottom) == -1)
        // The alternate screen (Zellij): nothing to scroll.
        let none = TerminalScrollbar(totalRows: 20, offset: 0, visibleRows: 20)
        #expect(SelectionRules.autoScrollStep(edge: -1, mode: .scrollback, scrollbar: none) == 0)
        #expect(SelectionRules.autoScrollStep(edge: 1, mode: .scrollback, scrollbar: none) == 0)
    }

    // MARK: Links

    @Test func aLinkBecomesTheSelectionOfItsCells() {
        let oneRow = TerminalLink(
            url: "https://example.com", segments: [LinkSegment(row: 2, columns: 4..<23)], source: .detected)
        #expect(
            SelectionRules.selection(for: oneRow)
                == TerminalSelection(SelectionPoint(column: 4, row: 2), SelectionPoint(column: 22, row: 2)))
        let wrapped = TerminalLink(
            url: "https://example.com/long",
            segments: [LinkSegment(row: 3, columns: 0..<6), LinkSegment(row: 2, columns: 30..<40)], source: .hyperlink)
        #expect(
            SelectionRules.selection(for: wrapped)
                == TerminalSelection(SelectionPoint(column: 30, row: 2), SelectionPoint(column: 5, row: 3)))
        #expect(SelectionRules.selection(for: TerminalLink(url: "x", segments: [], source: .detected)) == nil)
    }

    @Test func openLinkIsOfferedWhenTheSelectionIsExactlyOneURL() {
        let link = SelectionRules.openableLink(in: "https://example.com/a?b=1", mode: .inApp)
        #expect(link == SelectionRules.OpenableLink(url: "https://example.com/a?b=1", target: .inApp))
        #expect(SelectionRules.openableLink(in: "  https://example.com \n", mode: .system)?.target == .system)
        #expect(SelectionRules.openableLink(in: "www.example.com", mode: .inApp)?.url == "https://www.example.com")
        // Copy mode: an explicit Open still opens, in the app.
        #expect(SelectionRules.openableLink(in: "https://example.com", mode: .copy)?.target == .inApp)
        #expect(SelectionRules.openableLink(in: "mailto:me@example.com", mode: .inApp)?.target == .system)
    }

    @Test func openLinkIsNotOfferedForAnythingElse() {
        #expect(SelectionRules.openableLink(in: "", mode: .inApp) == nil)
        #expect(SelectionRules.openableLink(in: "plain words", mode: .inApp) == nil)
        #expect(SelectionRules.openableLink(in: "see https://example.com", mode: .inApp) == nil)
        #expect(SelectionRules.openableLink(in: "https://example.com\nhttps://example.org", mode: .inApp) == nil)
        #expect(SelectionRules.openableLink(in: "ssh://host/path", mode: .inApp) == nil, "detected, but never opened")
        #expect(SelectionRules.openableLink(in: "file:///etc/passwd", mode: .inApp) == nil)
        #expect(SelectionRules.openableLink(in: "javascript:alert(1)", mode: .inApp) == nil)
        #expect(SelectionRules.openableLink(in: "/home/user/file.txt", mode: .inApp) == nil)
    }

    // MARK: Copy

    @Test func theCopyToastCountsCharactersLikeAnOSC52Copy() {
        #expect(SelectionRules.copiedToast("hello") == ClipboardGate.copiedToast(characterCount: 5))
        #expect(SelectionRules.copiedToast("a👍b") == ClipboardGate.copiedToast(characterCount: 3))
    }

    // MARK: VoiceOver

    @Test func visibleTextJoinsSoftWrapsAndDropsEmptyEnds() {
        let rows = [
            row(0, ""), row(1, "$ echo a very long", wraps: true), row(2, " command"), row(3, "output  "),
            row(4, ""), row(5, "$"), row(6, ""), row(7, ""),
        ]
        #expect(SelectionRules.visibleText(rows: rows) == "$ echo a very long command\noutput\n\n$")
        #expect(SelectionRules.visibleText(rows: [row(0, ""), row(1, "   ")]) == nil)
        #expect(SelectionRules.visibleText(rows: []) == nil)
    }

    @Test func aWrapOnTheLastRowStillEndsTheText() {
        #expect(SelectionRules.visibleText(rows: [row(0, "abc", wraps: true)]) == "abc")
    }

    @Test func theLastLineIsTheLineAtOrAboveTheCursor() {
        let rows = [
            row(0, "$ make"), row(1, "error: something went", wraps: true), row(2, " wrong"), row(3, "$ "),
            row(4, ""), row(5, "status bar"),
        ]
        // The cursor on an empty prompt: the prompt line itself has text ("$").
        #expect(SelectionRules.lastLine(rows: rows, cursorRow: 3) == "$")
        // On the second row of a wrapped line: the whole line.
        #expect(SelectionRules.lastLine(rows: rows, cursorRow: 2) == "error: something went wrong")
        #expect(SelectionRules.lastLine(rows: rows, cursorRow: 0) == "$ make")
        // An empty row under the cursor: the line above.
        #expect(SelectionRules.lastLine(rows: rows, cursorRow: 4) == "$")
        // No cursor on screen (scrolled back): the last line with text.
        #expect(SelectionRules.lastLine(rows: rows, cursorRow: nil) == "status bar")
        #expect(SelectionRules.lastLine(rows: [row(0, ""), row(1, " ")], cursorRow: 0) == nil)
    }

    @Test func nothingAboveTheCursorFallsBackToTheLastLine() {
        let rows = [row(0, ""), row(1, ""), row(2, "below")]
        #expect(SelectionRules.lastLine(rows: rows, cursorRow: 0) == "below")
    }
}

@Suite struct SelectionTintTests {
    private func themeColors(_ theme: Theme) -> TerminalThemeColors { TerminalThemeColors(theme: theme)! }

    @Test func aThemeSelectionColourIsUsedTranslucent() {
        let tint = SelectionTint(themeSelection: TerminalColor(rgb: 0x44475A), background: TerminalColor(rgb: 0x282A36))
        #expect(tint.color == TerminalColor(rgb: 0x44475A))
        #expect(tint.opacity == SelectionTint.themeOpacity)
    }

    @Test func withoutOneDarkAndLightBackgroundsGetDifferentBlues() {
        let dark = SelectionTint(themeSelection: nil, background: TerminalColor(rgb: 0x282A36))
        let light = SelectionTint(themeSelection: nil, background: TerminalColor(rgb: 0xFDF6E3))
        #expect(dark != light)
        #expect(SelectionTint.luminance(dark.color) > SelectionTint.luminance(light.color))
    }

    /// Every bundled theme: the highlight is told apart from the background, and the
    /// theme's text stays readable under it (WCAG AA, or most of the contrast the theme
    /// has in the first place: Solarized's own text contrast is below 5).
    @Test func theDefaultTintIsVisibleAndLegibleOnEveryPresetTheme() {
        for theme in Presets.themePresets {
            let colors = themeColors(theme)
            let tint = colors.selectionTint
            #expect(tint == SelectionTint(themeSelection: nil, background: colors.background))
            let highlighted = tint.blended(over: colors.background)
            #expect(
                SelectionTint.contrast(highlighted, colors.background) >= 1.3,
                "\(theme.id): the highlight does not stand out from the background")
            // The text is under the tint too.
            let text = tint.blended(over: colors.foreground)
            let own = SelectionTint.contrast(colors.foreground, colors.background)
            #expect(
                SelectionTint.contrast(text, highlighted) >= min(4.5, 0.6 * own),
                "\(theme.id): text is hard to read inside the selection")
        }
    }

    @Test func aThemesOwnColourReachesTheTint() {
        var theme = Presets.dracula
        theme.selection = "#44475a"
        #expect(themeColors(theme).selectionTint.color == TerminalColor(rgb: 0x44475A))
        theme.selection = "nonsense"
        #expect(themeColors(theme).selection == nil, "an unusable colour falls back to the default tint")
    }

    @Test func blending() {
        let tint = SelectionTint(color: TerminalColor(r: 255, g: 0, b: 0), opacity: 0.5)
        #expect(tint.blended(over: TerminalColor(r: 0, g: 0, b: 255)) == TerminalColor(r: 128, g: 0, b: 128))
    }

    @Test func luminanceAndContrast() {
        #expect(SelectionTint.luminance(TerminalColor(rgb: 0x000000)) == 0)
        #expect(abs(SelectionTint.luminance(TerminalColor(rgb: 0xFFFFFF)) - 1) < 0.0001)
        #expect(abs(SelectionTint.contrast(TerminalColor(rgb: 0x000000), TerminalColor(rgb: 0xFFFFFF)) - 21) < 0.01)
    }
}
