import CGhosttyVT

/// The local text selection of a ``GhosttyTerminalEngine`` (ADR 0016).
///
/// ## How it is kept
///
/// The selection is **not** installed in the terminal (`GHOSTTY_TERMINAL_OPT_SELECTION`):
/// libghostty's render state treats a change of the terminal's own selection as a reason
/// to rebuild every row, and the renderer would rasterise the whole screen for every cell
/// a handle moves. Instead the two ends are *tracked grid references*
/// (`grid_ref_tracked.h`): handles that libghostty moves along with their cells when the
/// page list changes (output scrolling the screen, scrollback pruning). The render state
/// never hears of them; the app draws the highlight in a layer of its own.
///
/// A second pair of tracked references is the **anchor**: the word (or range, or line) a
/// selection started from, which a long-press drag grows from and shrinks back to.
///
/// ## Coordinates
///
/// Everything inside uses libghostty's *screen* coordinates (row 0 = the oldest row of
/// scrollback), because either end may be scrolled out of the viewport. The public API
/// speaks viewport rows; the two differ by the screen row at the top of the viewport.
///
/// ## When the selection ends by itself
///
/// - the grid is resized (`Core.resize`);
/// - the program switches between the primary and the alternate screen (checked after
///   every chunk of output while a selection exists: one `ghostty_terminal_get`);
/// - a tracked end reports "no value": its row left the scrollback or was erased together
///   with its page.
///
/// Text that a program overwrites in place does none of this. The ends stay on their
/// cells, and the selected text is whatever those cells hold when it is read.
///
/// One more case needs a third reference, the **probe**. Where rows scroll off the top
/// without a scrollback to go to (the alternate screen, a scrolled region), libghostty
/// does not discard a tracked reference whose row is gone: it parks it on the screen's
/// top-left cell. For the start of a selection that is the right answer (the selection
/// now begins at the top of the screen). When the *end* is parked, nothing of the
/// selection is left, but the two ends would go on naming one cell in the corner. The
/// probe sits in the last column of the end's row; when it is found anywhere else, the
/// row is gone and the selection with it.
///
/// Wide characters: an end that lands on the right half of a wide character is moved to
/// its left half (which carries the text) when the selection is set; the viewport range
/// reported for drawing covers both halves.
struct SelectionRefs {
    var start: GhosttyTrackedGridRef?
    var end: GhosttyTrackedGridRef?
    var anchorStart: GhosttyTrackedGridRef?
    var anchorEnd: GhosttyTrackedGridRef?
    /// In the last column of the end's row (see the type's comment).
    var probe: GhosttyTrackedGridRef?
    /// A selection exists (`start` and `end` are set).
    var isActive = false
    /// The screen (primary or alternate) the selection was made on.
    var screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY

    /// Frees the handles. Allowed before and after the terminal is freed.
    mutating func free() {
        ghostty_tracked_grid_ref_free(start)
        ghostty_tracked_grid_ref_free(end)
        ghostty_tracked_grid_ref_free(anchorStart)
        ghostty_tracked_grid_ref_free(anchorEnd)
        ghostty_tracked_grid_ref_free(probe)
        probe = nil
        start = nil
        end = nil
        anchorStart = nil
        anchorEnd = nil
        isActive = false
    }
}

extension Core {
    // MARK: Coordinates

    private var activeScreen: GhosttyTerminalScreen {
        var screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY
        _ = ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen)
        return screen
    }

    private func screenPoint(_ column: Int, _ row: Int) -> GhosttyPoint {
        var point = GhosttyPoint()
        point.tag = GHOSTTY_POINT_TAG_SCREEN
        point.value.coordinate = GhosttyPointCoordinate(x: UInt16(clamping: column), y: UInt32(clamping: row))
        return point
    }

    /// The cell at a screen position.
    private func screenRef(_ point: SelectionPoint) -> GhosttyGridRef? {
        guard point.column >= 0, point.column < cols, point.row >= 0 else { return nil }
        var ref = GhosttyGridRef()
        guard ghostty_terminal_grid_ref(terminal, screenPoint(point.column, point.row), &ref) == GHOSTTY_SUCCESS
        else { return nil }
        return ref
    }

    /// The screen position of a cell.
    private func screenPosition(of ref: GhosttyGridRef) -> SelectionPoint? {
        var ref = ref
        var coordinate = GhosttyPointCoordinate()
        guard ghostty_terminal_point_from_grid_ref(terminal, &ref, GHOSTTY_POINT_TAG_SCREEN, &coordinate)
            == GHOSTTY_SUCCESS
        else { return nil }
        return SelectionPoint(column: Int(coordinate.x), row: Int(coordinate.y))
    }

    private func screenPosition(of tracked: GhosttyTrackedGridRef?) -> SelectionPoint? {
        guard let tracked, ghostty_tracked_grid_ref_has_value(tracked) else { return nil }
        var coordinate = GhosttyPointCoordinate()
        guard ghostty_tracked_grid_ref_point(tracked, GHOSTTY_POINT_TAG_SCREEN, &coordinate) == GHOSTTY_SUCCESS
        else { return nil }
        return SelectionPoint(column: Int(coordinate.x), row: Int(coordinate.y))
    }

    /// The screen row shown in the viewport's first row.
    private var viewportTopRow: Int? {
        guard let ref = viewportRef(column: 0, row: 0) else { return nil }
        return screenPosition(of: ref)?.row
    }

    /// Rows of the screen: scrollback plus the live screen.
    private var screenRowCount: Int {
        var raw = GhosttyTerminalScrollbar()
        guard ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &raw) == GHOSTTY_SUCCESS else {
            return rows
        }
        return max(Int(clamping: raw.total), 1)
    }

    /// A viewport cell as a screen position, clamped to the grid and to the screen.
    private func screenPosition(viewportColumn column: Int, row: Int) -> SelectionPoint? {
        guard let top = viewportTopRow else { return nil }
        return SelectionPoint(
            column: min(max(column, 0), cols - 1), row: min(max(top + row, 0), screenRowCount - 1))
    }

    private func width(at point: SelectionPoint) -> GhosttyCellWide {
        var wide = GHOSTTY_CELL_WIDE_NARROW
        guard var ref = screenRef(point) else { return wide }
        var cell: GhosttyCell = 0
        if ghostty_grid_ref_cell(&ref, &cell) == GHOSTTY_SUCCESS {
            _ = ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &wide)
        }
        return wide
    }

    /// The left half of the wide character a position is on, or the position itself.
    private func onCharacter(_ point: SelectionPoint) -> SelectionPoint {
        guard point.column > 0, width(at: point) == GHOSTTY_CELL_WIDE_SPACER_TAIL else { return point }
        return SelectionPoint(column: point.column - 1, row: point.row)
    }

    // MARK: Tracking

    /// Points a tracked reference at a screen position, creating it on first use.
    private func track(_ slot: inout GhosttyTrackedGridRef?, at point: SelectionPoint) -> Bool {
        let target = screenPoint(point.column, point.row)
        if let existing = slot {
            return ghostty_tracked_grid_ref_set(existing, terminal, target) == GHOSTTY_SUCCESS
        }
        var created: GhosttyTrackedGridRef?
        guard ghostty_terminal_grid_ref_track(terminal, target, &created) == GHOSTTY_SUCCESS, created != nil else {
            return false
        }
        slot = created
        return true
    }

    /// Makes `selection` (screen coordinates) the selection; with `anchored`, also the
    /// anchor of later `extendSelection` calls.
    private func install(_ selection: TerminalSelection, anchored: Bool) -> Bool {
        let start = onCharacter(selection.start)
        let end = onCharacter(selection.end)
        guard screenRef(start) != nil, screenRef(end) != nil else { return false }
        guard track(&selectionRefs.start, at: start), track(&selectionRefs.end, at: end) else {
            clearSelection()
            return false
        }
        if cols > 1, !track(&selectionRefs.probe, at: SelectionPoint(column: cols - 1, row: end.row)) {
            clearSelection()
            return false
        }
        if anchored {
            guard track(&selectionRefs.anchorStart, at: start), track(&selectionRefs.anchorEnd, at: end) else {
                clearSelection()
                return false
            }
        }
        selectionRefs.isActive = true
        selectionRefs.screen = activeScreen
        return true
    }

    /// The selection in screen coordinates, ends in reading order. Drops a selection that
    /// lost its screen or its cells.
    private func screenSelection() -> TerminalSelection? {
        guard selectionRefs.isActive else { return nil }
        guard selectionRefs.screen == activeScreen, let start = screenPosition(of: selectionRefs.start),
            let end = screenPosition(of: selectionRefs.end)
        else {
            clearSelection()
            return nil
        }
        if cols > 1 {
            // The end's row scrolled off a screen without scrollback.
            guard let probe = screenPosition(of: selectionRefs.probe), probe.column == cols - 1, probe.row == end.row
            else {
                clearSelection()
                return nil
            }
        }
        return TerminalSelection(start, end)
    }

    private func anchorSelection() -> TerminalSelection? {
        guard selectionRefs.isActive, let start = screenPosition(of: selectionRefs.anchorStart),
            let end = screenPosition(of: selectionRefs.anchorEnd)
        else { return nil }
        return TerminalSelection(start, end)
    }

    /// Called after every chunk of output: a selection does not outlive its screen.
    func selectionAfterOutput() {
        guard selectionRefs.isActive, selectionRefs.screen != activeScreen else { return }
        clearSelection()
    }

    // MARK: Operations

    func clearSelection() {
        // The handles are kept for the next selection; a tracked reference that is not in
        // use costs nothing but its slot in the page list's pin set.
        selectionRefs.isActive = false
    }

    func selectWord(column: Int, row: Int) -> Bool {
        guard let ref = viewportRef(column: column, row: row) else { return false }
        var options = GhosttyTerminalSelectWordOptions()
        ghostty_sized_init(&options, MemoryLayout<GhosttyTerminalSelectWordOptions>.size)
        options.ref = ref
        var word = GhosttySelection()
        guard ghostty_terminal_select_word(terminal, &options, &word) == GHOSTTY_SUCCESS,
            let start = screenPosition(of: word.start), let end = screenPosition(of: word.end)
        else { return false }
        return install(TerminalSelection(start, end), anchored: true)
    }

    func setSelection(viewport selection: TerminalSelection) -> Bool {
        guard let start = screenPosition(viewportColumn: selection.start.column, row: selection.start.row),
            let end = screenPosition(viewportColumn: selection.end.column, row: selection.end.row)
        else { return false }
        return install(TerminalSelection(start, end), anchored: true)
    }

    func extendSelection(column: Int, row: Int) -> Bool {
        guard screenSelection() != nil, let anchor = anchorSelection(),
            let point = screenPosition(viewportColumn: column, row: row)
        else { return false }
        return install(anchor.extended(to: point), anchored: false)
    }

    func moveSelection(_ end: SelectionEnd, column: Int, row: Int) -> SelectionEnd? {
        guard let current = screenSelection(), let point = screenPosition(viewportColumn: column, row: row)
        else { return nil }
        let (moved, movedEnd) = current.moving(end, to: point)
        // The handles now define the selection: a later long-press drag starts from it.
        guard install(moved, anchored: true) else { return nil }
        return movedEnd
    }

    func selectLineOfSelection() -> Bool {
        guard let current = screenSelection(), let ref = screenRef(current.start) else { return false }
        var options = GhosttyTerminalSelectLineOptions()
        ghostty_sized_init(&options, MemoryLayout<GhosttyTerminalSelectLineOptions>.size)
        options.ref = ref
        options.semantic_prompt_boundary = false
        var line = GhosttySelection()
        guard ghostty_terminal_select_line(terminal, &options, &line) == GHOSTTY_SUCCESS,
            let start = screenPosition(of: line.start), let end = screenPosition(of: line.end)
        else { return false }
        return install(TerminalSelection(start, end), anchored: true)
    }

    func viewportSelection() -> TerminalSelection? {
        guard let selection = screenSelection(), let top = viewportTopRow else { return nil }
        var end = selection.end
        // Both halves of a wide character at the end are highlighted.
        if end.column + 1 < cols, width(at: end) == GHOSTTY_CELL_WIDE_WIDE { end.column += 1 }
        return TerminalSelection(selection.start, end).offset(rows: -top)
    }

    func selectedText() -> String? {
        guard let selection = screenSelection(), let start = screenRef(selection.start),
            let end = screenRef(selection.end)
        else { return nil }
        var formatter: GhosttyFormatter?
        guard ghostty_formatter_terminal_new(nil, &formatter, terminal) == GHOSTTY_SUCCESS, let formatter else {
            return nil
        }
        defer { ghostty_formatter_free(formatter) }

        // What Ghostty copies: plain text, soft wraps joined, trailing blanks dropped.
        var range = GhosttySelection(start: start, end: end, rectangle: false)
        var unwrap = true
        var trim = true
        guard ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_SELECTION, &range) == GHOSTTY_SUCCESS,
            ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrap) == GHOSTTY_SUCCESS,
            ghostty_formatter_set(formatter, GHOSTTY_FORMATTER_OPT_TRIM, &trim) == GHOSTTY_SUCCESS
        else { return nil }

        var bytes: UnsafeMutablePointer<UInt8>?
        var length = 0
        guard ghostty_formatter_format_alloc(formatter, nil, &bytes, &length) == GHOSTTY_SUCCESS else { return nil }
        defer { ghostty_free(nil, bytes, length) }
        guard let bytes, length > 0 else { return "" }
        return String(decoding: UnsafeBufferPointer(start: bytes, count: length), as: UTF8.self)
    }
}
