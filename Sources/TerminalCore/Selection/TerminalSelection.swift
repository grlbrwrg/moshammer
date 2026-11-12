/// A cell of a text selection: a column and a row.
///
/// Rows are viewport rows (0 = the top row on screen) wherever a selection is handed to or
/// taken from a ``TerminalEngine``; a row may then lie **outside** the viewport (negative, or
/// at or beyond the row count) when that end of the selection is scrolled out of view.
/// Points order the way text reads: by row, then by column.
public struct SelectionPoint: Hashable, Comparable, Sendable {
    public var column: Int
    public var row: Int

    public init(column: Int, row: Int) {
        self.column = column
        self.row = row
    }

    public static func < (a: SelectionPoint, b: SelectionPoint) -> Bool {
        a.row != b.row ? a.row < b.row : a.column < b.column
    }
}

/// One of the two ends of a selection, in reading order.
public enum SelectionEnd: Hashable, Sendable {
    case start
    case end

    public var other: SelectionEnd { self == .start ? .end : .start }
}

/// A stream selection (not a rectangle): every cell from `start` to `end` in reading order,
/// both included. Rows between the two are selected in full.
public struct TerminalSelection: Hashable, Sendable {
    public private(set) var start: SelectionPoint
    public private(set) var end: SelectionPoint

    /// The selection between two cells, given in either order.
    public init(_ a: SelectionPoint, _ b: SelectionPoint) {
        start = min(a, b)
        end = max(a, b)
    }

    public func contains(column: Int, row: Int) -> Bool {
        let point = SelectionPoint(column: column, row: row)
        return start <= point && point <= end
    }

    /// The selection after one end was dragged to `point`. Dragging an end past the other one
    /// swaps them: the other end stays where it is, and `moved` says which end the dragged
    /// point now is (so the drag carries on with that handle).
    public func moving(_ end: SelectionEnd, to point: SelectionPoint) -> (selection: TerminalSelection, moved: SelectionEnd) {
        let fixed = end == .start ? self.end : start
        let selection = TerminalSelection(fixed, point)
        if point == fixed { return (selection, end) }
        return (selection, point < fixed ? .start : .end)
    }

    /// This selection grown to include `point` (the long-press drag: the word that was pressed
    /// stays selected, and the selection reaches from it to the finger, cell by cell).
    public func extended(to point: SelectionPoint) -> TerminalSelection {
        if point < start { return TerminalSelection(point, end) }
        if point > end { return TerminalSelection(start, point) }
        return self
    }

    /// The same selection with every row shifted (viewport ↔ screen coordinates).
    public func offset(rows: Int) -> TerminalSelection {
        TerminalSelection(
            SelectionPoint(column: start.column, row: start.row + rows),
            SelectionPoint(column: end.column, row: end.row + rows))
    }
}

/// The selected columns of one viewport row, both included.
public struct SelectionRowSpan: Hashable, Sendable {
    public var row: Int
    public var columns: ClosedRange<Int>

    public init(row: Int, columns: ClosedRange<Int>) {
        self.row = row
        self.columns = columns
    }
}

/// A rectangle in view points (y grows down).
public struct SelectionRect: Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
}

/// Where a selection is on screen: the geometry between cells and view points for the
/// highlight, the two handles and the drags. Pure; the UIKit layer only applies it.
///
/// - The grid starts at the view's origin; a cell is `cellWidth` × `cellHeight` points.
/// - **Highlight:** one rectangle per selected viewport row. Rows between the first and the
///   last are highlighted over the full grid width.
/// - **Handles:** the start handle stands on the left edge of the first cell with its knob
///   above the row; the end handle on the right edge of the last cell with its knob below.
///   A handle whose row is scrolled out of the viewport does not exist.
/// - **Hit-testing:** a touch grabs a handle when it is within `handleReach` points of the
///   handle's stem or knob (a 44 pt wide target); if both are in reach, the nearer one.
public struct SelectionLayout: Equatable, Sendable {
    public var grid: TerminalSize
    public var cellWidth: Double
    public var cellHeight: Double
    /// Radius of a handle's knob.
    public var knobRadius = 5.0
    /// Half the width of a handle's touch target.
    public var handleReach = 22.0
    /// A drag this close to the top or bottom edge scrolls the local scrollback.
    public var autoScrollMargin = 28.0

    public init(grid: TerminalSize, cellWidth: Double, cellHeight: Double) {
        self.grid = grid
        self.cellWidth = max(cellWidth, 0.01)
        self.cellHeight = max(cellHeight, 0.01)
    }

    // MARK: Highlight

    /// The selected part of every viewport row the selection touches, top to bottom.
    public func spans(for selection: TerminalSelection) -> [SelectionRowSpan] {
        guard grid.cols > 0, grid.rows > 0 else { return [] }
        let first = max(selection.start.row, 0)
        let last = min(selection.end.row, grid.rows - 1)
        guard first <= last else { return [] }
        var spans: [SelectionRowSpan] = []
        spans.reserveCapacity(last - first + 1)
        for row in first...last {
            let from = row == selection.start.row ? min(max(selection.start.column, 0), grid.cols - 1) : 0
            let to = row == selection.end.row ? min(max(selection.end.column, 0), grid.cols - 1) : grid.cols - 1
            guard from <= to else { continue }
            spans.append(SelectionRowSpan(row: row, columns: from...to))
        }
        return spans
    }

    public func rect(for span: SelectionRowSpan) -> SelectionRect {
        SelectionRect(
            x: Double(span.columns.lowerBound) * cellWidth, y: Double(span.row) * cellHeight,
            width: Double(span.columns.count) * cellWidth, height: cellHeight)
    }

    public func rects(for selection: TerminalSelection) -> [SelectionRect] {
        spans(for: selection).map(rect(for:))
    }

    /// The box around the visible part of the selection (the edit menu's anchor); `nil` when
    /// none of it is in the viewport.
    public func boundingRect(for selection: TerminalSelection) -> SelectionRect? {
        let rects = rects(for: selection)
        guard let first = rects.first, let last = rects.last else { return nil }
        let minX = rects.map(\.x).min() ?? first.x
        let maxX = rects.map(\.maxX).max() ?? first.maxX
        return SelectionRect(x: minX, y: first.y, width: maxX - minX, height: last.maxY - first.y)
    }

    // MARK: Handles

    /// A handle's stem: a vertical line of one cell height. `nil` when that end is outside
    /// the viewport.
    public func handleStem(_ end: SelectionEnd, of selection: TerminalSelection) -> (x: Double, top: Double, bottom: Double)? {
        let point = end == .start ? selection.start : selection.end
        guard point.row >= 0, point.row < grid.rows else { return nil }
        let column = min(max(point.column, 0), max(grid.cols - 1, 0))
        let x = Double(end == .start ? column : column + 1) * cellWidth
        let top = Double(point.row) * cellHeight
        return (x, top, top + cellHeight)
    }

    /// The centre of a handle's knob: above the row for the start, below it for the end.
    public func handleKnob(_ end: SelectionEnd, of selection: TerminalSelection) -> GesturePoint? {
        guard let stem = handleStem(end, of: selection) else { return nil }
        return GesturePoint(x: stem.x, y: end == .start ? stem.top - knobRadius : stem.bottom + knobRadius)
    }

    /// The handle a touch at `point` grabs, if any.
    public func handle(at point: GesturePoint, of selection: TerminalSelection) -> SelectionEnd? {
        var best: (end: SelectionEnd, distance: Double)?
        for end in [SelectionEnd.end, .start] {
            guard let stem = handleStem(end, of: selection) else { continue }
            // The touch target reaches from the knob's far side to the stem's other end.
            let top = end == .start ? stem.top - 2 * knobRadius : stem.top
            let bottom = end == .start ? stem.bottom : stem.bottom + 2 * knobRadius
            let dx = abs(point.x - stem.x)
            let dy = point.y < top ? top - point.y : (point.y > bottom ? point.y - bottom : 0)
            guard dx <= handleReach, dy <= handleReach else { continue }
            let distance = (dx * dx + dy * dy).squareRoot()
            if best == nil || distance < best!.distance { best = (end, distance) }
        }
        return best?.end
    }

    /// The point a handle drag is measured from: the middle of the handle's stem. The glue
    /// keeps the offset between this and the finger for the length of a drag, so the handle
    /// does not jump under the finger when it is grabbed by its knob.
    public func handleGrip(_ end: SelectionEnd, of selection: TerminalSelection) -> GesturePoint? {
        guard let stem = handleStem(end, of: selection) else { return nil }
        return GesturePoint(x: stem.x, y: (stem.top + stem.bottom) / 2)
    }

    // MARK: Drags

    /// The viewport cell under a point, clamped to the grid.
    public func cell(at point: GesturePoint) -> SelectionPoint {
        SelectionPoint(
            column: min(max(Int((point.x / cellWidth).rounded(.down)), 0), max(grid.cols - 1, 0)),
            row: min(max(Int((point.y / cellHeight).rounded(.down)), 0), max(grid.rows - 1, 0)))
    }

    /// The cell a handle is dragged to, for a grip position (see `handleGrip`). A handle sits
    /// on a cell boundary, so it snaps to the nearest one: the start handle selects from the
    /// cell right of the boundary, the end handle up to the cell left of it.
    public func dragTarget(for end: SelectionEnd, grip: GesturePoint) -> SelectionPoint {
        let boundary = Int((grip.x / cellWidth).rounded())
        let column = end == .start ? boundary : boundary - 1
        return SelectionPoint(
            column: min(max(column, 0), max(grid.cols - 1, 0)),
            row: min(max(Int((grip.y / cellHeight).rounded(.down)), 0), max(grid.rows - 1, 0)))
    }

    /// Whether a drag at this height should scroll the local scrollback: -1 = up (towards
    /// older lines), 1 = down, 0 = no. `viewHeight` is the terminal view's height.
    public func autoScrollDirection(y: Double, viewHeight: Double) -> Int {
        if y < autoScrollMargin { return -1 }
        if y > viewHeight - autoScrollMargin { return 1 }
        return 0
    }
}
