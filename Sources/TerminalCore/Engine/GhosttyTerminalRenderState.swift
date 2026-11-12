import CGhosttyVT

/// ``TerminalRenderState`` on top of libghostty-vt's render state.
///
/// Not `Sendable`: it belongs to the thread that draws. It keeps its engine
/// alive; the engine does not know about it, so there is no reference cycle.
///
/// `update()` holds the engine's lock only for libghostty's `begin_update`,
/// the phase that reads the terminal. The rest of the update and all reads
/// use memory owned by the render state.
public final class GhosttyTerminalRenderState: TerminalRenderState {
    private let engine: GhosttyTerminalEngine
    private var state: GhosttyRenderState?
    private var rowIterator: GhosttyRenderStateRowIterator?
    private var rowCells: GhosttyRenderStateRowCells?

    public private(set) var dirty = TerminalDirtyState.none
    public private(set) var size = TerminalSize(cols: 0, rows: 0)
    public private(set) var colors = TerminalRenderColors(
        foreground: TerminalColor(rgb: 0xFFFFFF), background: TerminalColor(rgb: 0x000000), cursor: nil,
        palette: [])
    public private(set) var cursor = TerminalCursor(
        position: nil, isOnWideTail: false, style: .block, isVisible: false, isBlinking: false)

    /// Reused for every row handed to `forEachRow`'s body.
    private var row = TerminalRenderRow(y: 0, isDirty: false, wrapsToNextRow: false, cells: [])
    private var codepoints = [UInt32](repeating: 0, count: 16)

    init(engine: GhosttyTerminalEngine) throws(TerminalEngineError) {
        self.engine = engine
        // Stored properties are all initialized here, so `deinit` frees
        // whatever exists if a later allocation fails.
        if let error = TerminalEngineError(ghostty_render_state_new(nil, &state)) { throw error }
        if let error = TerminalEngineError(ghostty_render_state_row_iterator_new(nil, &rowIterator)) { throw error }
        if let error = TerminalEngineError(ghostty_render_state_row_cells_new(nil, &rowCells)) { throw error }
    }

    deinit {
        ghostty_render_state_row_cells_free(rowCells)
        ghostty_render_state_row_iterator_free(rowIterator)
        ghostty_render_state_free(state)
    }

    // MARK: Updating

    @discardableResult
    public func update(honoringRenderHold: Bool) -> TerminalRenderUpdate {
        let state = self.state
        let held = engine.withCore { core -> Bool in
            if honoringRenderHold, core.isRenderHeld(now: .now) { return true }
            _ = ghostty_render_state_begin_update(state, core.terminal)
            return false
        }
        if held { return .held }
        _ = ghostty_render_state_end_update(state)
        refreshGlobals()
        return .updated
    }

    public func markClean() {
        _ = ghostty_render_state_clean(state)
        dirty = .none
    }

    private func refreshGlobals() {
        var rawDirty = GHOSTTY_RENDER_STATE_DIRTY_FALSE
        _ = ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_DIRTY, &rawDirty)
        dirty =
            switch rawDirty {
            case GHOSTTY_RENDER_STATE_DIRTY_FALSE: .none
            case GHOSTTY_RENDER_STATE_DIRTY_PARTIAL: .partial
            default: .full
            }

        var cols: UInt16 = 0
        var rows: UInt16 = 0
        _ = ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_COLS, &cols)
        _ = ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_ROWS, &rows)
        size = TerminalSize(cols: Int(cols), rows: Int(rows))

        var rawCursor = GhosttyRenderStateCursor()
        ghostty_sized_init(&rawCursor, MemoryLayout<GhosttyRenderStateCursor>.size)
        if ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_CURSOR, &rawCursor) == GHOSTTY_SUCCESS {
            let style: TerminalCursor.Style =
                switch rawCursor.visual_style {
                case GHOSTTY_CURSOR_STYLE_BAR: .bar
                case GHOSTTY_CURSOR_STYLE_UNDERLINE: .underline
                case GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW: .hollowBlock
                default: .block
                }
            let inViewport = rawCursor.viewport_has_value
            cursor = TerminalCursor(
                position: inViewport
                    ? TerminalPosition(column: Int(rawCursor.viewport_x), row: Int(rawCursor.viewport_y)) : nil,
                isOnWideTail: inViewport && rawCursor.wide_tail,
                style: style,
                isVisible: rawCursor.visible,
                isBlinking: rawCursor.blinking)
        }

        var rawColors = GhosttyRenderStateColors()
        ghostty_sized_init(&rawColors, MemoryLayout<GhosttyRenderStateColors>.size)
        if ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_COLORS, &rawColors) == GHOSTTY_SUCCESS {
            colors.foreground = TerminalColor(rawColors.foreground)
            colors.background = TerminalColor(rawColors.background)
            colors.cursor = rawColors.cursor_has_value ? TerminalColor(rawColors.cursor) : nil
            // The palette rarely changes; only rebuild the array when it did.
            withUnsafeBytes(of: &rawColors.palette) { bytes in
                let palette = bytes.bindMemory(to: GhosttyColorRgb.self)
                let unchanged =
                    colors.palette.count == palette.count
                    && zip(colors.palette, palette).allSatisfy { $0 == TerminalColor($1) }
                if !unchanged { colors.palette = palette.map(TerminalColor.init) }
            }
        }
    }

    // MARK: Rows

    public func forEachRow(dirtyOnly: Bool, _ body: (TerminalRenderRow) -> Void) {
        guard let rowIterator else { return }
        var handle: GhosttyRenderStateRowIterator? = rowIterator
        guard ghostty_render_state_get(state, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &handle) == GHOSTTY_SUCCESS
        else { return }

        if dirtyOnly {
            var y: UInt16 = 0
            while ghostty_render_state_row_iterator_next_dirty(rowIterator, &y) {
                loadRow(y: Int(y))
                body(row)
            }
        } else {
            var y = 0
            while ghostty_render_state_row_iterator_next(rowIterator) {
                loadRow(y: y)
                body(row)
                y += 1
            }
        }
    }

    /// Fills `row` from the iterator's current row.
    private func loadRow(y: Int) {
        row.y = y

        var rowDirty = false
        _ = ghostty_render_state_row_get(rowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_DIRTY, &rowDirty)
        row.isDirty = rowDirty || dirty == .full

        var raw: GhosttyRow = 0
        var wraps = false
        if ghostty_render_state_row_get(rowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_RAW, &raw) == GHOSTTY_SUCCESS {
            _ = ghostty_row_get(raw, GHOSTTY_ROW_DATA_WRAP, &wraps)
        }
        row.wrapsToNextRow = wraps

        // Reuses the array's storage unless the previous body kept a copy.
        row.cells.removeAll(keepingCapacity: true)
        guard let rowCells else { return }
        var handle: GhosttyRenderStateRowCells? = rowCells
        guard ghostty_render_state_row_get(rowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &handle) == GHOSTTY_SUCCESS
        else { return }
        while ghostty_render_state_row_cells_next(rowCells) {
            row.cells.append(loadCell(rowCells))
        }
    }

    private func loadCell(_ cells: GhosttyRenderStateRowCells) -> TerminalCell {
        var cell = TerminalCell()

        var raw: GhosttyCell = 0
        _ = ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw)

        var wide = GHOSTTY_CELL_WIDE_NARROW
        _ = ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &wide)
        cell.width =
            switch wide {
            case GHOSTTY_CELL_WIDE_WIDE: .wide
            case GHOSTTY_CELL_WIDE_SPACER_TAIL: .spacerTail
            case GHOSTTY_CELL_WIDE_SPACER_HEAD: .spacerHead
            default: .narrow
            }

        // Text.
        var length: UInt32 = 0
        _ = ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN, &length)
        if length == 1 {
            var codepoint: UInt32 = 0
            _ = ghostty_cell_get(raw, GHOSTTY_CELL_DATA_CODEPOINT, &codepoint)
            cell.text = String(Unicode.Scalar(codepoint) ?? "\u{FFFD}")
        } else if length > 1 {
            if codepoints.count < Int(length) { codepoints = [UInt32](repeating: 0, count: Int(length)) }
            let count = codepoints.withUnsafeMutableBufferPointer { buffer -> Int in
                var graphemes = GhosttyCodepointBuffer(ptr: buffer.baseAddress, cap: buffer.count, len: 0)
                let result = ghostty_render_state_row_cells_get(
                    cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF, &graphemes)
                return result == GHOSTTY_SUCCESS ? min(graphemes.len, buffer.count) : 0
            }
            var cluster = String.UnicodeScalarView()
            for value in codepoints[..<count] { cluster.append(Unicode.Scalar(value) ?? "\u{FFFD}") }
            cell.text = String(cluster)
        }

        // Style. Unstyled cells (the common case) skip the style fetch.
        var hasStyling = false
        _ = ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING, &hasStyling)
        if hasStyling {
            var style = GhosttyStyle()
            if ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style)
                == GHOSTTY_SUCCESS
            {
                // The low eight flag bits match `TerminalCell.Attributes`.
                cell.attributes = TerminalCell.Attributes(rawValue: style.flags & 0x00FF)
                cell.underline =
                    switch (style.flags >> 8) & 0x7 {
                    case 1: .single
                    case 2: .double
                    case 3: .curly
                    case 4: .dotted
                    case 5: .dashed
                    default: .none
                    }
                switch UInt32(style.underline_color.tag) {
                case GHOSTTY_STYLE_COLOR_PALETTE.rawValue:
                    let index = Int(style.underline_color.value.palette)
                    if index < colors.palette.count { cell.underlineColor = colors.palette[index] }
                case GHOSTTY_STYLE_COLOR_RGB.rawValue:
                    cell.underlineColor = TerminalColor(style.underline_color.value.rgb)
                default:
                    break
                }
            }
            var foreground = GhosttyColorRgb()
            if ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &foreground)
                == GHOSTTY_SUCCESS
            {
                cell.foreground = TerminalColor(foreground)
            }
        }

        // A background can also come from the cell content itself (erased
        // cells that only carry a colour), so it is always queried.
        var background = GhosttyColorRgb()
        if ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &background)
            == GHOSTTY_SUCCESS
        {
            cell.background = TerminalColor(background)
        }

        var hasHyperlink = false
        _ = ghostty_cell_get(raw, GHOSTTY_CELL_DATA_HAS_HYPERLINK, &hasHyperlink)
        if hasHyperlink { cell.attributes.insert(.hyperlink) }

        return cell
    }
}

extension TerminalColor {
    init(_ rgb: GhosttyColorRgb) {
        self.init(r: rgb.r, g: rgb.g, b: rgb.b)
    }
}
