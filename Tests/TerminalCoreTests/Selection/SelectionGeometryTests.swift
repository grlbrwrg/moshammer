import TerminalCore
import Testing

@Suite struct TerminalSelectionTests {
    private func point(_ column: Int, _ row: Int) -> SelectionPoint { SelectionPoint(column: column, row: row) }

    @Test func pointsOrderLikeText() {
        #expect(point(5, 0) < point(0, 1))
        #expect(point(1, 2) < point(2, 2))
        #expect(!(point(2, 2) < point(2, 2)))
        #expect(point(0, -1) < point(0, 0))
    }

    @Test func theEndsAreAlwaysInReadingOrder() {
        let selection = TerminalSelection(point(3, 4), point(7, 1))
        #expect(selection.start == point(7, 1))
        #expect(selection.end == point(3, 4))
        #expect(TerminalSelection(point(1, 1), point(1, 1)).start == point(1, 1))
    }

    @Test func aStreamSelectionContainsWholeRowsInBetween() {
        let selection = TerminalSelection(point(5, 1), point(2, 3))
        #expect(!selection.contains(column: 4, row: 1))
        #expect(selection.contains(column: 5, row: 1))
        #expect(selection.contains(column: 79, row: 1))
        #expect(selection.contains(column: 0, row: 2))
        #expect(selection.contains(column: 2, row: 3))
        #expect(!selection.contains(column: 3, row: 3))
        #expect(!selection.contains(column: 0, row: 0))
        #expect(!selection.contains(column: 0, row: 4))
    }

    @Test func movingAnEndKeepsTheOther() {
        let selection = TerminalSelection(point(5, 1), point(9, 1))
        let grown = selection.moving(.end, to: point(3, 2))
        #expect(grown.selection == TerminalSelection(point(5, 1), point(3, 2)))
        #expect(grown.moved == .end)
        let earlier = selection.moving(.start, to: point(0, 0))
        #expect(earlier.selection == TerminalSelection(point(0, 0), point(9, 1)))
        #expect(earlier.moved == .start)
    }

    @Test func draggingAnEndPastTheOtherSwapsThem() {
        let selection = TerminalSelection(point(5, 1), point(9, 1))
        let swapped = selection.moving(.start, to: point(2, 2))
        #expect(swapped.selection == TerminalSelection(point(9, 1), point(2, 2)))
        #expect(swapped.moved == .end)
        let back = selection.moving(.end, to: point(1, 1))
        #expect(back.selection == TerminalSelection(point(1, 1), point(5, 1)))
        #expect(back.moved == .start)
        // Onto the other end: one cell, and the dragged handle keeps its role.
        let onto = selection.moving(.start, to: point(9, 1))
        #expect(onto.selection == TerminalSelection(point(9, 1), point(9, 1)))
        #expect(onto.moved == .start)
    }

    @Test func extendingGrowsTowardsThePointAndNeverShrinks() {
        let word = TerminalSelection(point(5, 1), point(9, 1))
        #expect(word.extended(to: point(12, 1)) == TerminalSelection(point(5, 1), point(12, 1)))
        #expect(word.extended(to: point(0, 3)) == TerminalSelection(point(5, 1), point(0, 3)))
        #expect(word.extended(to: point(70, 0)) == TerminalSelection(point(70, 0), point(9, 1)))
        #expect(word.extended(to: point(7, 1)) == word)
        #expect(word.extended(to: point(5, 1)) == word)
    }

    @Test func offsettingRows() {
        let selection = TerminalSelection(point(5, 1), point(9, 3)).offset(rows: -2)
        #expect(selection == TerminalSelection(point(5, -1), point(9, 1)))
    }
}

@Suite struct SelectionLayoutTests {
    private func point(_ column: Int, _ row: Int) -> SelectionPoint { SelectionPoint(column: column, row: row) }
    /// 10 × 5 cells of 8 × 16 points: an 80 × 80 point grid.
    private let layout = SelectionLayout(grid: TerminalSize(cols: 10, rows: 5), cellWidth: 8, cellHeight: 16)

    @Test func oneRowIsOneRectangle() {
        let selection = TerminalSelection(point(2, 1), point(4, 1))
        #expect(layout.spans(for: selection) == [SelectionRowSpan(row: 1, columns: 2...4)])
        #expect(layout.rects(for: selection) == [SelectionRect(x: 16, y: 16, width: 24, height: 16)])
    }

    @Test func rowsInBetweenAreSelectedInFull() {
        let selection = TerminalSelection(point(7, 1), point(2, 3))
        #expect(
            layout.spans(for: selection) == [
                SelectionRowSpan(row: 1, columns: 7...9),
                SelectionRowSpan(row: 2, columns: 0...9),
                SelectionRowSpan(row: 3, columns: 0...2),
            ])
        #expect(layout.boundingRect(for: selection) == SelectionRect(x: 0, y: 16, width: 80, height: 48))
    }

    @Test func aSelectionReachingOutOfTheViewportIsClipped() {
        // Starts three rows above the viewport, ends below it.
        let selection = TerminalSelection(point(4, -3), point(1, 9))
        let spans = layout.spans(for: selection)
        #expect(spans.count == 5)
        #expect(spans.allSatisfy { $0.columns == 0...9 })
        // Ends inside.
        let partly = TerminalSelection(point(4, -3), point(1, 0))
        #expect(layout.spans(for: partly) == [SelectionRowSpan(row: 0, columns: 0...1)])
    }

    @Test func aSelectionOutsideTheViewportHasNoGeometry() {
        let above = TerminalSelection(point(0, -4), point(5, -1))
        #expect(layout.spans(for: above).isEmpty)
        #expect(layout.boundingRect(for: above) == nil)
        #expect(layout.handleStem(.start, of: above) == nil)
        #expect(layout.handleStem(.end, of: above) == nil)
        #expect(layout.handle(at: GesturePoint(x: 0, y: 0), of: above) == nil)
        let below = TerminalSelection(point(0, 5), point(5, 6))
        #expect(layout.spans(for: below).isEmpty)
    }

    @Test func anEmptyGridHasNoGeometry() {
        let empty = SelectionLayout(grid: TerminalSize(cols: 0, rows: 0), cellWidth: 8, cellHeight: 16)
        #expect(empty.spans(for: TerminalSelection(point(0, 0), point(3, 3))).isEmpty)
    }

    @Test func handlesStandOnTheOuterEdgesOfTheSelection() throws {
        let selection = TerminalSelection(point(2, 1), point(4, 2))
        let start = try #require(layout.handleStem(.start, of: selection))
        #expect(start.x == 16)
        #expect(start.top == 16)
        #expect(start.bottom == 32)
        let end = try #require(layout.handleStem(.end, of: selection))
        #expect(end.x == 40, "the right edge of column 4")
        #expect(end.top == 32)
        #expect(end.bottom == 48)
        // Knobs: above the start, below the end.
        #expect(layout.handleKnob(.start, of: selection) == GesturePoint(x: 16, y: 11))
        #expect(layout.handleKnob(.end, of: selection) == GesturePoint(x: 40, y: 53))
        #expect(layout.handleGrip(.start, of: selection) == GesturePoint(x: 16, y: 24))
        #expect(layout.handleGrip(.end, of: selection) == GesturePoint(x: 40, y: 40))
    }

    @Test func onlyTheHandleInTheViewportExists() {
        let selection = TerminalSelection(point(2, -2), point(4, 2))
        #expect(layout.handleStem(.start, of: selection) == nil)
        #expect(layout.handleStem(.end, of: selection) != nil)
        #expect(layout.handle(at: GesturePoint(x: 40, y: 40), of: selection) == .end)
        #expect(layout.handle(at: GesturePoint(x: 16, y: 0), of: selection) == nil)
    }

    @Test func aTouchGrabsAHandleWithinReach() {
        // Far apart: rows 0 and 4.
        let selection = TerminalSelection(point(1, 0), point(8, 4))
        // On the start's knob, its stem, and 20 pt beside it.
        #expect(layout.handle(at: GesturePoint(x: 8, y: -4), of: selection) == .start)
        #expect(layout.handle(at: GesturePoint(x: 8, y: 8), of: selection) == .start)
        #expect(layout.handle(at: GesturePoint(x: 28, y: 8), of: selection) == .start)
        #expect(layout.handle(at: GesturePoint(x: 31, y: 8), of: selection) == nil, "23 pt away")
        #expect(layout.handle(at: GesturePoint(x: 8, y: 39), of: selection) == nil, "23 pt below the stem")
        #expect(layout.handle(at: GesturePoint(x: 72, y: 85), of: selection) == .end)
        #expect(layout.handle(at: GesturePoint(x: 60, y: 70), of: selection) == .end)
        #expect(layout.handle(at: GesturePoint(x: 40, y: 40), of: selection) == nil, "in the middle of the text")
    }

    @Test func betweenTwoHandlesTheNearerOneWins() {
        // One short word: the handles are 16 pt apart.
        let selection = TerminalSelection(point(4, 2), point(5, 2))
        #expect(layout.handle(at: GesturePoint(x: 34, y: 40), of: selection) == .start)
        #expect(layout.handle(at: GesturePoint(x: 46, y: 40), of: selection) == .end)
        // Exactly in the middle: the end (the one a reader extends).
        #expect(layout.handle(at: GesturePoint(x: 40, y: 40), of: selection) == .end)
        // Above the word the start's knob is nearer, below it the end's.
        #expect(layout.handle(at: GesturePoint(x: 40, y: 22), of: selection) == .start)
        #expect(layout.handle(at: GesturePoint(x: 40, y: 58), of: selection) == .end)
    }

    @Test func cellsUnderAPointAreClampedToTheGrid() {
        #expect(layout.cell(at: GesturePoint(x: 0, y: 0)) == point(0, 0))
        #expect(layout.cell(at: GesturePoint(x: 23.9, y: 31.9)) == point(2, 1))
        #expect(layout.cell(at: GesturePoint(x: 24, y: 32)) == point(3, 2))
        #expect(layout.cell(at: GesturePoint(x: -30, y: -5)) == point(0, 0))
        #expect(layout.cell(at: GesturePoint(x: 500, y: 500)) == point(9, 4))
    }

    @Test func aGrabbedHandleStaysWhereItIs() throws {
        let selection = TerminalSelection(point(2, 1), point(4, 2))
        for end in [SelectionEnd.start, .end] {
            let grip = try #require(layout.handleGrip(end, of: selection))
            let target = layout.dragTarget(for: end, grip: grip)
            #expect(target == (end == .start ? selection.start : selection.end))
        }
    }

    @Test func aDraggedHandleSnapsToTheNearestCellBoundary() {
        // Start handle: selects from the cell right of the boundary.
        #expect(layout.dragTarget(for: .start, grip: GesturePoint(x: 19, y: 20)) == point(2, 1))
        #expect(layout.dragTarget(for: .start, grip: GesturePoint(x: 21, y: 20)) == point(3, 1))
        // End handle: selects up to the cell left of the boundary.
        #expect(layout.dragTarget(for: .end, grip: GesturePoint(x: 19, y: 20)) == point(1, 1))
        #expect(layout.dragTarget(for: .end, grip: GesturePoint(x: 21, y: 20)) == point(2, 1))
        // Clamped.
        #expect(layout.dragTarget(for: .end, grip: GesturePoint(x: -40, y: -40)) == point(0, 0))
        #expect(layout.dragTarget(for: .start, grip: GesturePoint(x: 400, y: 400)) == point(9, 4))
        #expect(layout.dragTarget(for: .end, grip: GesturePoint(x: 400, y: 400)) == point(9, 4))
    }

    @Test func dragsNearTheEdgesScroll() {
        #expect(layout.autoScrollDirection(y: 10, viewHeight: 300) == -1)
        #expect(layout.autoScrollDirection(y: -20, viewHeight: 300) == -1)
        #expect(layout.autoScrollDirection(y: 28, viewHeight: 300) == 0)
        #expect(layout.autoScrollDirection(y: 150, viewHeight: 300) == 0)
        #expect(layout.autoScrollDirection(y: 272, viewHeight: 300) == 0)
        #expect(layout.autoScrollDirection(y: 273, viewHeight: 300) == 1)
        #expect(layout.autoScrollDirection(y: 400, viewHeight: 300) == 1)
    }
}
