import TerminalCore
import Testing

/// The cursor after byte sequences captured from real programs (Zellij 0.45.1
/// and Fedora's bash 5.3), drawn frame by frame as the renderer does.
@Suite struct CursorCapturedSequenceTests {
    /// What Zellij sends for one typed character: the whole pane row inside
    /// a synchronized-output block, then the cursor is shown and placed.
    static func zellijEcho(_ typed: String, cursorColumn: Int) -> (head: String, tail: String) {
        let padding = String(repeating: " ", count: 35 - typed.count)
        return (
            "\u{1b}[?2026h\u{1b}[?25l\u{1b}[2;1H\u{1b}[m\u{1b}[32m\u{1b}[49m\u{1b}[59m\u{1b}[29m\u{1b}[28m\u{1b}[27m"
                + "\u{1b}[25m\u{1b}[25m\u{1b}[1m\u{1b}[24m\u{1b}[22m\u{1b}[1m\u{1b}[23m\u{1b}]8;;\u{1b}\\tester@moshammer-test"
                + "\u{1b}[m\u{1b}]8;;\u{1b}\\:\u{1b}[34m\u{1b}[1m~\u{1b}[m\u{1b}]8;;\u{1b}\\$ \(typed)\(padding)",
            "\u{1b}[?25h\u{1b}[2;\(cursorColumn + 1)H\u{1b}[m\u{1b}[0 q\u{1b}[?2026l"
        )
    }

    /// One frame of `CoreTextRenderer.render`; returns the cursor to draw, or
    /// `nil` when the frame is held or nothing changed.
    private func frame(_ state: any TerminalRenderState, shown: inout TerminalCursor?) -> TerminalRenderUpdate {
        guard state.update() == .updated else { return .held }
        if state.dirty == .none, state.cursor == shown { return .updated }
        _ = state.dirtyRowIndices()
        shown = state.cursor
        state.markClean()
        return .updated
    }

    @Test func zellijEchoInOneChunk() throws {
        let engine = try GhosttyTerminalEngine(cols: 60, rows: 30)
        let state = try engine.makeRenderState()
        var shown: TerminalCursor?
        var typed = ""
        for (index, character) in ["q", "j", "z"].enumerated() {
            typed += character
            let echo = Self.zellijEcho(typed, cursorColumn: 26 + index)
            engine.feed(echo.head + echo.tail)
            // A status-bar update Zellij sends a little later.
            engine.feed("\u{1b}P26661nCgoKBXByb2JlEgEB\u{1b}\\")
            #expect(frame(state, shown: &shown) == .updated)
            #expect(shown?.position == TerminalPosition(column: 26 + index, row: 1))
            #expect(shown?.isVisible == true)
            #expect(state.rows()[1].text.contains("$ " + typed + " "))
        }
    }

    /// The block split across two packets with frames in between: nothing of
    /// the half-drawn state is shown, and the frame after the block ends has
    /// the final cursor without any further output.
    @Test func zellijEchoSplitAcrossChunks() throws {
        let engine = try GhosttyTerminalEngine(cols: 60, rows: 30)
        let state = try engine.makeRenderState()
        var shown: TerminalCursor?
        let first = Self.zellijEcho("q", cursorColumn: 26)
        engine.feed(first.head + first.tail)
        #expect(frame(state, shown: &shown) == .updated)

        let echo = Self.zellijEcho("qj", cursorColumn: 27)
        engine.feed(echo.head)
        #expect(frame(state, shown: &shown) == .held)
        #expect(frame(state, shown: &shown) == .held)
        #expect(shown?.position == TerminalPosition(column: 26, row: 1))
        #expect(shown?.isVisible == true)

        engine.feed(echo.tail)
        #expect(!engine.isRenderHeld)
        #expect(frame(state, shown: &shown) == .updated)
        #expect(shown?.position == TerminalPosition(column: 27, row: 1))
        #expect(shown?.isVisible == true)
    }

    /// A hold that is never released ends by timeout; the next frame then
    /// shows the engine's state as it is.
    @Test func holdTimeoutReleasesTheCursor() async throws {
        let engine = try GhosttyTerminalEngine(cols: 60, rows: 30, renderHoldTimeout: .milliseconds(50))
        let state = try engine.makeRenderState()
        var shown: TerminalCursor?
        engine.feed("\u{1b}[?2026h\u{1b}[2;1Habc")
        #expect(frame(state, shown: &shown) == .held)
        try await Task.sleep(for: .milliseconds(80))
        #expect(frame(state, shown: &shown) == .updated)
        #expect(shown?.position == TerminalPosition(column: 3, row: 1))
    }

    /// Fedora's prompt (title, OSC 3008 context, bracketed paste, colours),
    /// then single-byte echoes with an idle frame before each, as on the
    /// phone where the key press itself wakes the display link.
    @Test func fedoraBashPromptAndEcho() throws {
        let engine = try GhosttyTerminalEngine(cols: 55, rows: 30)
        let state = try engine.makeRenderState()
        var shown: TerminalCursor?
        engine.feed(
            "\u{1b}]0;albert@fedora:/tmp\u{07}\u{1b}]3008;start=8d9f4737-f8d0-4526-98e2-ac0edf9e5899;type=shell;"
                + "user=albert;hostname=fedora;pid=3450393;cwd=/tmp\u{1b}\\\u{1b}[?2004h\u{1b}[0m\u{1b}[32malbert@fedora"
                + "\u{1b}[0m:\u{1b}[32m/tmp\u{1b}[0m$ ")
        _ = frame(state, shown: &shown)
        #expect(shown?.position == TerminalPosition(column: 20, row: 0))
        for (index, character) in ["q", "j", "z"].enumerated() {
            engine.scrollViewportToBottom()
            _ = frame(state, shown: &shown)
            engine.feed(character)
            _ = frame(state, shown: &shown)
            #expect(shown?.position == TerminalPosition(column: 21 + index, row: 0))
            #expect(shown?.isOnWideTail == false)
            #expect(shown?.isVisible == true)
        }
    }
}
