import TerminalCore
import Testing

@Suite struct CursorLagTests {
    /// The renderer's loop: update, read, mark clean, once per frame.
    @Test func cursorFollowsEachTypedCharacter() throws {
        let engine = try GhosttyTerminalEngine(cols: 40, rows: 5)
        let state = try engine.makeRenderState()
        _ = state.update(honoringRenderHold: true)
        state.markClean()
        var columns: [Int] = []
        for character in ["a", "b", "c", "d"] {
            engine.feed(character)
            _ = state.update(honoringRenderHold: true)
            columns.append(state.cursor.position?.column ?? -1)
            _ = state.dirtyRowIndices()
            state.markClean()
        }
        #expect(columns == [1, 2, 3, 4])
    }

    @Test func cursorFollowsWithoutReadingRows() throws {
        let engine = try GhosttyTerminalEngine(cols: 40, rows: 5)
        let state = try engine.makeRenderState()
        var columns: [Int] = []
        for character in ["a", "b", "c", "d"] {
            engine.feed(character)
            _ = state.update(honoringRenderHold: true)
            columns.append(state.cursor.position?.column ?? -1)
        }
        #expect(columns == [1, 2, 3, 4])
    }

    /// Zellij-style: text, then an absolute cursor move, in one chunk.
    @Test func cursorFollowsAbsoluteMoves() throws {
        let engine = try GhosttyTerminalEngine(cols: 40, rows: 5)
        let state = try engine.makeRenderState()
        var columns: [Int] = []
        for (index, character) in ["a", "b", "c"].enumerated() {
            engine.feed("\u{1b}[?25l\u{1b}[2;\(index + 3)H\(character)\u{1b}[2;\(index + 4)H\u{1b}[?25h")
            _ = state.update(honoringRenderHold: true)
            columns.append(state.cursor.position?.column ?? -1)
            state.markClean()
        }
        #expect(columns == [3, 4, 5])
    }

    /// The text and the cursor move arrive in separate chunks, with a frame
    /// in between (a multiplexer redrawing a pane, then placing the cursor).
    @Test func cursorOnlyChangeIsSeenByTheNextUpdate() throws {
        let engine = try GhosttyTerminalEngine(cols: 40, rows: 5)
        let state = try engine.makeRenderState()
        engine.feed("\u{1b}[2;3Hab")
        _ = state.update(honoringRenderHold: true)
        state.markClean()
        #expect(state.cursor.position == TerminalPosition(column: 4, row: 1))

        engine.feed("\u{1b}[2;10H")
        _ = state.update(honoringRenderHold: true)
        #expect(state.dirty == .none)
        #expect(state.cursor.position == TerminalPosition(column: 9, row: 1))
        state.markClean()

        engine.feed("\u{1b}[C")
        _ = state.update(honoringRenderHold: true)
        #expect(state.cursor.position == TerminalPosition(column: 10, row: 1))

        // Hide and show without moving.
        engine.feed("\u{1b}[?25l")
        _ = state.update(honoringRenderHold: true)
        #expect(!state.cursor.isVisible)
        engine.feed("\u{1b}[?25h")
        _ = state.update(honoringRenderHold: true)
        #expect(state.cursor.isVisible)
    }
}
