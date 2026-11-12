import CGhosttyVT
import XCTest

/// Smoke test for the vendored libghostty-vt archive: proves that the module
/// imports, the archive links, and the parts of the C API that TerminalEngine
/// needs behave as documented.
final class CGhosttyVTTests: XCTestCase {
    // MARK: Helpers

    /// Collects the bytes the terminal writes back to the pty.
    private final class PtySink {
        var bytes: [UInt8] = []
        var text: String { String(decoding: bytes, as: UTF8.self) }
    }

    private func makeTerminal(cols: UInt16 = 80, rows: UInt16 = 24) throws -> GhosttyTerminal {
        var terminal: GhosttyTerminal?
        XCTAssertEqual(ghostty_terminal_new(nil, &terminal, cols, rows), GHOSTTY_SUCCESS)
        return try XCTUnwrap(terminal)
    }

    private func write(_ terminal: GhosttyTerminal, _ string: String) {
        let bytes = Array(string.utf8)
        ghostty_terminal_vt_write(terminal, bytes, bytes.count)
    }

    private func get<T: FixedWidthInteger>(
        _ terminal: GhosttyTerminal, _ key: GhosttyTerminalData, into value: inout T
    ) {
        let result = withUnsafeMutablePointer(to: &value) { ghostty_terminal_get(terminal, key, $0) }
        XCTAssertEqual(result, GHOSTTY_SUCCESS, "terminal_get \(key)")
    }

    private func cursor(_ terminal: GhosttyTerminal) -> (x: Int, y: Int) {
        var x: UInt16 = .max
        var y: UInt16 = .max
        get(terminal, GHOSTTY_TERMINAL_DATA_CURSOR_X, into: &x)
        get(terminal, GHOSTTY_TERMINAL_DATA_CURSOR_Y, into: &y)
        return (Int(x), Int(y))
    }

    private func size(_ terminal: GhosttyTerminal) -> (cols: Int, rows: Int) {
        var cols: UInt16 = 0
        var rows: UInt16 = 0
        get(terminal, GHOSTTY_TERMINAL_DATA_COLS, into: &cols)
        get(terminal, GHOSTTY_TERMINAL_DATA_ROWS, into: &rows)
        return (Int(cols), Int(rows))
    }

    private func mode(_ terminal: GhosttyTerminal, dec value: UInt16) -> Bool {
        var config = GhosttyTerminalModeConfig(mode: ghostty_mode_new(value, false), value: false)
        XCTAssertEqual(ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MODE, &config), GHOSTTY_SUCCESS)
        return config.value
    }

    private func gridRef(_ terminal: GhosttyTerminal, x: Int, y: Int) throws -> GhosttyGridRef {
        var point = GhosttyPoint()
        point.tag = GHOSTTY_POINT_TAG_ACTIVE
        point.value.coordinate = GhosttyPointCoordinate(x: UInt16(x), y: UInt32(y))
        var ref = GhosttyGridRef()
        XCTAssertEqual(ghostty_terminal_grid_ref(terminal, point, &ref), GHOSTTY_SUCCESS, "grid_ref \(x),\(y)")
        return ref
    }

    /// The grapheme cluster stored in one cell, read through the grid API.
    private func cellText(_ terminal: GhosttyTerminal, x: Int, y: Int) throws -> String {
        var ref = try gridRef(terminal, x: x, y: y)
        var codepoints = [UInt32](repeating: 0, count: 16)
        var written = 0
        XCTAssertEqual(ghostty_grid_ref_graphemes(&ref, &codepoints, codepoints.count, &written), GHOSTTY_SUCCESS)
        return String(String.UnicodeScalarView(codepoints.prefix(written).compactMap(Unicode.Scalar.init)))
    }

    private func cellWide(_ terminal: GhosttyTerminal, x: Int, y: Int) throws -> GhosttyCellWide {
        var ref = try gridRef(terminal, x: x, y: y)
        var cell: GhosttyCell = 0
        XCTAssertEqual(ghostty_grid_ref_cell(&ref, &cell), GHOSTTY_SUCCESS)
        var wide = GHOSTTY_CELL_WIDE_NARROW
        XCTAssertEqual(ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &wide), GHOSTTY_SUCCESS)
        return wide
    }

    private func rowText(_ terminal: GhosttyTerminal, y: Int, cols: Int) throws -> String {
        var text = ""
        for x in 0..<cols {
            let cell = try cellText(terminal, x: x, y: y)
            // Empty cells and wide-character spacers have no text of their own.
            if cell.isEmpty {
                if try cellWide(terminal, x: x, y: y) == GHOSTTY_CELL_WIDE_NARROW { text += " " }
            } else {
                text += cell
            }
        }
        while text.hasSuffix(" ") { text.removeLast() }
        return text
    }

    // MARK: Tests

    func testHeaderVersionMatchesLinkedLibrary() {
        let runtime = String(cString: ghostty_version())
        XCTAssertEqual(runtime, GHOSTTY_VT_VERSION)
        XCTAssertEqual(runtime, String(cString: cghosttyvt_header_version()))
        XCTAssertEqual(
            GHOSTTY_VT_VERSION,
            "\(GHOSTTY_VT_VERSION_MAJOR).\(GHOSTTY_VT_VERSION_MINOR).\(GHOSTTY_VT_VERSION_PATCH)")
        XCTAssertEqual(GHOSTTY_VT_VERSION_MAJOR, 1)
    }

    func testWriteReadBackModesRepliesAndResize() throws {
        let terminal = try makeTerminal(cols: 80, rows: 24)
        defer { ghostty_terminal_free(terminal) }
        XCTAssertEqual(size(terminal).cols, 80)
        XCTAssertEqual(size(terminal).rows, 24)

        // --- Plain text with SGR colour -----------------------------------
        write(terminal, "hello \u{1b}[31mworld\u{1b}[0m\r\n")
        XCTAssertEqual(try rowText(terminal, y: 0, cols: 80), "hello world")
        XCTAssertEqual(cursor(terminal).x, 0)
        XCTAssertEqual(cursor(terminal).y, 1)

        // "hello" has no style; "world" has palette colour 1 (red) as foreground.
        var plainRef = try gridRef(terminal, x: 0, y: 0)
        var plain = GhosttyStyle()
        XCTAssertEqual(ghostty_grid_ref_style(&plainRef, &plain), GHOSTTY_SUCCESS)
        XCTAssertEqual(Int32(plain.fg_color.tag), Int32(GHOSTTY_STYLE_COLOR_NONE.rawValue))
        var redRef = try gridRef(terminal, x: 6, y: 0)
        var red = GhosttyStyle()
        XCTAssertEqual(ghostty_grid_ref_style(&redRef, &red), GHOSTTY_SUCCESS)
        XCTAssertEqual(Int32(red.fg_color.tag), Int32(GHOSTTY_STYLE_COLOR_PALETTE.rawValue))
        XCTAssertEqual(red.fg_color.value.palette, 1)

        // --- Wide (CJK) and emoji -----------------------------------------
        // Grapheme clustering (mode 2027) keeps the ZWJ family in one cell.
        write(terminal, "\u{1b}[?2027h")
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        write(terminal, "a\u{4E16}\u{754C}\u{1F600}\(family)z")
        XCTAssertEqual(try cellText(terminal, x: 0, y: 1), "a")
        XCTAssertEqual(try cellText(terminal, x: 1, y: 1), "\u{4E16}")
        XCTAssertEqual(try cellWide(terminal, x: 1, y: 1), GHOSTTY_CELL_WIDE_WIDE)
        XCTAssertEqual(try cellWide(terminal, x: 2, y: 1), GHOSTTY_CELL_WIDE_SPACER_TAIL)
        XCTAssertEqual(try cellText(terminal, x: 3, y: 1), "\u{754C}")
        XCTAssertEqual(try cellText(terminal, x: 5, y: 1), "\u{1F600}")
        XCTAssertEqual(try cellWide(terminal, x: 5, y: 1), GHOSTTY_CELL_WIDE_WIDE)
        XCTAssertEqual(try cellText(terminal, x: 7, y: 1), family)
        XCTAssertEqual(try cellWide(terminal, x: 7, y: 1), GHOSTTY_CELL_WIDE_WIDE)
        XCTAssertEqual(try cellText(terminal, x: 9, y: 1), "z")
        XCTAssertEqual(try rowText(terminal, y: 1, cols: 80), "a\u{4E16}\u{754C}\u{1F600}\(family)z")
        // 1 + 2 + 2 + 2 + 2 + 1 columns.
        XCTAssertEqual(cursor(terminal).x, 10)
        XCTAssertEqual(cursor(terminal).y, 1)

        // --- Render state sees the same content and cursor ----------------
        try checkRenderState(terminal, expectedRow0: "hello world", cursorX: 10, cursorY: 1)

        // --- DEC private modes via escape sequences -----------------------
        XCTAssertFalse(mode(terminal, dec: 2026))
        XCTAssertFalse(mode(terminal, dec: 2004))
        write(terminal, "\u{1b}[?2026h\u{1b}[?2004h")
        XCTAssertTrue(mode(terminal, dec: 2026), "synchronized output")
        XCTAssertTrue(mode(terminal, dec: 2004), "bracketed paste")
        write(terminal, "\u{1b}[?2026l")
        XCTAssertFalse(mode(terminal, dec: 2026))
        XCTAssertTrue(mode(terminal, dec: 2004))
        write(terminal, "\u{1b}[?2004l")
        XCTAssertFalse(mode(terminal, dec: 2004))

        // --- Replies to the pty -------------------------------------------
        let sink = PtySink()
        let userdata = Unmanaged.passUnretained(sink).toOpaque()
        XCTAssertEqual(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_USERDATA, userdata), GHOSTTY_SUCCESS)
        let writePty: GhosttyTerminalWritePtyFn = { _, userdata, data, len in
            guard let userdata, let data else { return }
            let sink = Unmanaged<PtySink>.fromOpaque(userdata).takeUnretainedValue()
            sink.bytes.append(contentsOf: UnsafeBufferPointer(start: data, count: len))
        }
        XCTAssertEqual(
            ghostty_terminal_set(
                terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY, unsafeBitCast(writePty, to: UnsafeRawPointer.self)),
            GHOSTTY_SUCCESS)

        // DSR 6: cursor position report, 1-based row;column.
        write(terminal, "\u{1b}[6n")
        XCTAssertEqual(sink.text, "\u{1b}[2;11R")

        // DECRQM for 2004 while set: CSI ? 2004 ; 1 $ y.
        sink.bytes.removeAll()
        write(terminal, "\u{1b}[?2004h\u{1b}[?2004$p")
        XCTAssertEqual(sink.text, "\u{1b}[?2004;1$y")

        // Removing the callback stops the replies.
        sink.bytes.removeAll()
        XCTAssertEqual(ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY, nil), GHOSTTY_SUCCESS)
        write(terminal, "\u{1b}[6n")
        XCTAssertTrue(sink.bytes.isEmpty)

        // --- Resize --------------------------------------------------------
        XCTAssertEqual(ghostty_terminal_resize(terminal, 40, 10, 8, 16), GHOSTTY_SUCCESS)
        XCTAssertEqual(size(terminal).cols, 40)
        XCTAssertEqual(size(terminal).rows, 10)
        XCTAssertEqual(try rowText(terminal, y: 0, cols: 40), "hello world")
        XCTAssertEqual(ghostty_terminal_resize(terminal, 0, 10, 8, 16), GHOSTTY_INVALID_VALUE)
        var widthPx: UInt32 = 0
        get(terminal, GHOSTTY_TERMINAL_DATA_WIDTH_PX, into: &widthPx)
        XCTAssertEqual(widthPx, 40 * 8)
    }

    private func checkRenderState(
        _ terminal: GhosttyTerminal, expectedRow0: String, cursorX: UInt16, cursorY: UInt16
    ) throws {
        var stateOrNil: GhosttyRenderState?
        XCTAssertEqual(ghostty_render_state_new(nil, &stateOrNil), GHOSTTY_SUCCESS)
        let state = try XCTUnwrap(stateOrNil)
        defer { ghostty_render_state_free(state) }
        XCTAssertEqual(ghostty_render_state_update(state, terminal), GHOSTTY_SUCCESS)

        var cols: UInt16 = 0
        XCTAssertEqual(ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_COLS, &cols), GHOSTTY_SUCCESS)
        XCTAssertEqual(cols, 80)
        var dirty = GHOSTTY_RENDER_STATE_DIRTY_FALSE
        XCTAssertEqual(ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty), GHOSTTY_SUCCESS)
        XCTAssertNotEqual(dirty, GHOSTTY_RENDER_STATE_DIRTY_FALSE, "first update must report dirty state")

        var hasCursor = false
        var x: UInt16 = .max
        var y: UInt16 = .max
        XCTAssertEqual(
            ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_HAS_VALUE, &hasCursor),
            GHOSTTY_SUCCESS)
        XCTAssertTrue(hasCursor)
        XCTAssertEqual(ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_X, &x), GHOSTTY_SUCCESS)
        XCTAssertEqual(ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_Y, &y), GHOSTTY_SUCCESS)
        XCTAssertEqual(x, cursorX)
        XCTAssertEqual(y, cursorY)

        // Walk row 0 through the row iterator and the per-row cell cursor.
        var iteratorOrNil: GhosttyRenderStateRowIterator?
        XCTAssertEqual(ghostty_render_state_row_iterator_new(nil, &iteratorOrNil), GHOSTTY_SUCCESS)
        let iterator = try XCTUnwrap(iteratorOrNil)
        defer { ghostty_render_state_row_iterator_free(iterator) }
        var cellsOrNil: GhosttyRenderStateRowCells?
        XCTAssertEqual(ghostty_render_state_row_cells_new(nil, &cellsOrNil), GHOSTTY_SUCCESS)
        let cells = try XCTUnwrap(cellsOrNil)
        defer { ghostty_render_state_row_cells_free(cells) }

        // These two keys take the pre-allocated handle by address and fill it.
        var iteratorHandle: GhosttyRenderStateRowIterator? = iterator
        XCTAssertEqual(
            ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &iteratorHandle),
            GHOSTTY_SUCCESS)
        XCTAssertTrue(ghostty_render_state_row_iterator_next(iterator))
        var cellsHandle: GhosttyRenderStateRowCells? = cells
        XCTAssertEqual(
            ghostty_render_state_row_get(iterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &cellsHandle),
            GHOSTTY_SUCCESS)

        var text = ""
        var redCells = 0
        while ghostty_render_state_row_cells_next(cells) {
            var length: UInt32 = 0
            XCTAssertEqual(
                ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN, &length),
                GHOSTTY_SUCCESS)
            guard length > 0 else {
                text += " "
                continue
            }
            var raw: GhosttyCell = 0
            XCTAssertEqual(
                ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw),
                GHOSTTY_SUCCESS)
            var codepoint: UInt32 = 0
            XCTAssertEqual(ghostty_cell_get(raw, GHOSTTY_CELL_DATA_CODEPOINT, &codepoint), GHOSTTY_SUCCESS)
            text.unicodeScalars.append(try XCTUnwrap(Unicode.Scalar(codepoint)))

            var foreground = GhosttyColorRgb()
            let result = ghostty_render_state_row_cells_get(
                cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &foreground)
            if result == GHOSTTY_SUCCESS { redCells += 1 } else { XCTAssertEqual(result, GHOSTTY_NO_VALUE) }
        }
        while text.hasSuffix(" ") { text.removeLast() }
        XCTAssertEqual(text, expectedRow0)
        XCTAssertEqual(redCells, 5, "only the five cells of 'world' carry a foreground colour")
    }

    func testManyTerminalsAreIndependentAndFreeCleanly() throws {
        var terminals: [GhosttyTerminal] = []
        for index in 0..<32 {
            let terminal = try makeTerminal(cols: 20, rows: 5)
            write(terminal, "t\(index)")
            terminals.append(terminal)
        }
        for (index, terminal) in terminals.enumerated() {
            XCTAssertEqual(try rowText(terminal, y: 0, cols: 20), "t\(index)")
            ghostty_terminal_free(terminal)
        }
        ghostty_terminal_free(nil)
    }
}
