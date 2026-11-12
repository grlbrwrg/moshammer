/// Writes the terminal bytes that turn one ``HostScreen`` into another, for the terminal
/// emulator of the app (ADR 0019).
///
/// The server's diff for a new state starts at a state the app's emulator may have left
/// already. The receiver applies it to its own copy of that state and then needs bytes
/// from what the emulator shows to the result: these. They use the repertoire the server
/// itself uses (rule D-1), so ``HostScreen/apply(_:)`` understands them. The writer relies
/// on that: it applies every byte it writes to a working copy of the old screen, and reads
/// cursor, rendition and cells from there instead of keeping its own idea of them.
///
/// What is done once and not per state: the bell rings when the bell count differs, the
/// clipboard and the titles are sent when their contents differ. A state reached by two
/// routes therefore rings once.
enum HostScreenDiff {
    /// - Parameter repaint: clear the screen and paint everything, whatever `old` holds in
    ///   its cells. Always done when the size changed: the app resizes its emulator by
    ///   itself, which rearranges what it shows.
    static func bytes(from old: HostScreen, to new: HostScreen, repaint: Bool = false) -> [UInt8] {
        self.checked(from: old, to: new, repaint: repaint).bytes
    }

    /// The bytes, and whether a terminal in `old` that takes them shows `new` afterwards,
    /// as far as our own emulator can tell (``HostScreen/shows(_:)``). The tests say it
    /// always does; the receiver asks all the same and repaints when it does not, so that
    /// a fault here costs a repaint and not a wrong screen.
    static func checked(from old: HostScreen, to new: HostScreen, repaint: Bool = false) -> (bytes: [UInt8], exact: Bool) {
        let repaint = repaint || old.cols != new.cols || old.rows != new.rows
        guard repaint || old != new else { return ([], true) }
        var writer = Writer(old: old, new: new)
        writer.run(repaint: repaint)
        return (writer.out, writer.understood && writer.screen.shows(new))
    }

    private struct Writer {
        let old: HostScreen
        let new: HostScreen
        /// What the emulator holds while we write: `old` with `out` applied.
        var screen: HostScreen
        var out: [UInt8] = []
        /// Our own emulator took everything we wrote.
        private(set) var understood = true
        private var applied = 0
        /// The emulator's cursor may not be where ours is (see `put`).
        private var cursorUncertain = false

        init(old: HostScreen, new: HostScreen) {
            self.old = old
            self.new = new
            self.screen = old.cols == new.cols && old.rows == new.rows ? old : old.resized(cols: new.cols, rows: new.rows)
        }

        mutating func run(repaint: Bool) {
            self.events()
            if repaint {
                // What the server's own repaint starts with (rule S-9).
                self.hideCursor()
                self.write("\u{1b}[r\u{1b}[0m\u{1b}[H\u{1b}[2J")
            } else {
                self.scroll()
            }
            for row in 0..<self.new.rows where self.screen.lines[row] != self.new.lines[row] {
                self.hideCursor()
                self.paint(row: row)
            }
            if self.screen.regionTop != self.new.regionTop || self.screen.regionBottom != self.new.regionBottom {
                if self.new.regionTop == 0, self.new.regionBottom == self.new.rows - 1 {
                    self.write("\u{1b}[r")
                } else {
                    self.write("\u{1b}[\(self.new.regionTop + 1);\(self.new.regionBottom + 1)r")
                }
            }
            self.modes()
            self.finishCursor()
        }

        // MARK: Output

        /// Writes bytes and applies them to the working copy.
        private mutating func write(_ string: String) {
            self.out.append(contentsOf: string.utf8)
            self.sync()
        }

        private mutating func sync() {
            let from = self.applied
            self.applied = self.out.count
            let understood = self.out.withUnsafeBufferPointer { buffer in
                self.screen.apply(UnsafeBufferPointer(rebasing: buffer[from...]))
            }
            if !understood { self.understood = false }
        }

        private mutating func move(to x: Int, _ y: Int) {
            if !self.cursorUncertain, !self.screen.wrapPending, self.screen.cursorX == x, self.screen.cursorY == y { return }
            self.cursorUncertain = false
            self.write("\u{1b}[\(y + 1);\(x + 1)H")
        }

        private mutating func select(_ style: HostScreen.Style) {
            guard style != self.screen.style else { return }
            var text = "\u{1b}[0"
            let names: [(UInt16, Int)] = [
                (HostScreen.Style.bold, 1), (HostScreen.Style.faint, 2), (HostScreen.Style.italic, 3),
                (HostScreen.Style.underline, 4), (HostScreen.Style.blink, 5), (HostScreen.Style.inverse, 7),
                (HostScreen.Style.invisible, 8), (HostScreen.Style.strikethrough, 9),
            ]
            for (bit, code) in names where style.attributes & bit != 0 { text += ";\(code)" }
            for (color, base) in [(style.foreground, 38), (style.background, 48)] where color != 0 {
                if color >> 24 == 1 {
                    text += ";\(base);5;\(color & 0xff)"
                } else {
                    text += ";\(base);2;\(color >> 16 & 0xff);\(color >> 8 & 0xff);\(color & 0xff)"
                }
            }
            self.write(text + "m")
        }

        /// Writes the character of `column` in the new screen's `row` at the cursor.
        private mutating func put(row: Int, column: Int) {
            let cell = self.new.lines[row].cells[column]
            let extras = self.new.lines[row].combining[column]
            self.select(cell.style)
            Self.encode(cell.scalar, into: &self.out)
            for extra in extras ?? [] { Self.encode(extra, into: &self.out) }
            self.sync()
            // After anything but plain narrow text the next cell is addressed again: the
            // app's emulator may count such a character differently (a flag, an emoji).
            if cell.kind != HostScreen.Cell.narrow || extras != nil || cell.scalar >= 0x1f000 {
                self.cursorUncertain = true
            }
        }

        static func encode(_ scalar: UInt32, into out: inout [UInt8]) {
            switch scalar {
            case 0..<0x80:
                out.append(UInt8(scalar))
            case 0x80..<0x800:
                out.append(0xc0 | UInt8(scalar >> 6))
                out.append(0x80 | UInt8(scalar & 0x3f))
            case 0x800..<0x10000:
                out.append(0xe0 | UInt8(scalar >> 12))
                out.append(0x80 | UInt8(scalar >> 6 & 0x3f))
                out.append(0x80 | UInt8(scalar & 0x3f))
            default:
                out.append(0xf0 | UInt8(scalar >> 18 & 0x07))
                out.append(0x80 | UInt8(scalar >> 12 & 0x3f))
                out.append(0x80 | UInt8(scalar >> 6 & 0x3f))
                out.append(0x80 | UInt8(scalar & 0x3f))
            }
        }

        // MARK: Things that are not cells

        private mutating func events() {
            if self.new.bellCount != self.old.bellCount {
                self.out.append(0x07)
                self.sync()
            }
            let titleChanged = self.new.title != self.old.title
            let iconChanged = self.new.iconName != self.old.iconName
            if titleChanged, iconChanged, self.new.title == self.new.iconName, let title = self.new.title {
                self.command("0;", title)
            } else {
                if iconChanged, let icon = self.new.iconName { self.command("1;", icon) }
                if titleChanged, let title = self.new.title { self.command("2;", title) }
            }
            if self.new.clipboard != self.old.clipboard, let clipboard = self.new.clipboard {
                self.command("52;", clipboard)
            }
        }

        private mutating func command(_ prefix: String, _ payload: [UInt8]) {
            self.out.append(contentsOf: ("\u{1b}]" + prefix).utf8)
            // A payload cannot hold the terminator: it was cut at one when it was read.
            self.out.append(contentsOf: payload)
            self.out.append(0x07)
            self.sync()
        }

        /// The cursor is not shown while cells are written, as in the server's diffs: a
        /// frame drawn in the middle of the bytes would show it wandering.
        private mutating func hideCursor() {
            if self.screen.mode(25) { self.write("\u{1b}[?25l") }
        }

        private mutating func modes() {
            for number in Set(self.screen.modes.keys).union(self.new.modes.keys).sorted() {
                let value = self.new.mode(number)
                if value != self.screen.mode(number) { self.write("\u{1b}[?\(number)\(value ? "h" : "l")") }
            }
        }

        /// Cursor, pending wrap and rendition of the new state.
        private mutating func finishCursor() {
            let x = self.new.cursorX
            let y = self.new.cursorY
            if self.new.wrapPending, self.endOfRow(y) {
                // The cursor waits behind the last character of the row.
            } else {
                // Also leaves a pending wrap of our own writing.
                self.move(to: x, y)
            }
            self.select(self.new.style)
        }

        /// Writes the last character of `row` again, which leaves the emulator waiting to
        /// wrap: the only way into that state. `false` when the row does not end in one.
        private mutating func endOfRow(_ row: Int) -> Bool {
            let cols = self.new.cols
            let last = self.new.lines[row].cells[cols - 1]
            if last.kind == HostScreen.Cell.narrow, last.scalar != 0 {
                self.move(to: cols - 1, row)
                self.put(row: row, column: cols - 1)
            } else if last.kind == HostScreen.Cell.wideTail, cols >= 2 {
                self.move(to: cols - 2, row)
                self.put(row: row, column: cols - 2)
            } else {
                return false
            }
            return true
        }

        // MARK: Scrolling

        private func hasText(_ row: HostScreen.Row) -> Bool {
            row.cells.contains { !$0.isEmpty }
        }

        /// When the top of the new screen is the old screen moved up, scroll the emulator
        /// instead of repainting: fewer bytes, and the rows that leave at the top go where
        /// the emulator keeps what scrolled off (its scrollback), as with the server's own
        /// diffs, which scroll the same way (rule D-3).
        private mutating func scroll() {
            let rows = self.new.rows
            guard rows >= 2 else { return }
            var best: (shift: Int, length: Int, weight: Int) = (0, 0, 0)
            for shift in 1..<rows {
                var length = 0
                var weight = 0
                while length + shift < rows, self.new.lines[length] == self.screen.lines[length + shift] {
                    if self.hasText(self.new.lines[length]) { weight += 1 }
                    length += 1
                }
                if weight > best.weight { best = (shift, length, weight) }
            }
            // Worth it when it saves repainting rows with something on them, and more of
            // them than have to be repainted because they were right where they stood.
            guard best.weight >= 1 else { return }
            let bottom = best.length + best.shift
            var unchanged = 0
            for row in 0..<bottom where self.new.lines[row] == self.screen.lines[row] && self.hasText(self.new.lines[row]) {
                unchanged += 1
            }
            guard best.weight > unchanged else { return }

            self.hideCursor()
            self.select(HostScreen.Style())
            self.out.append(contentsOf: "\u{1b}[1;\(bottom)r\u{1b}[\(bottom);1H".utf8)
            self.out.append(contentsOf: repeatElement(0x0a, count: best.shift))
            self.write("\u{1b}[r")
        }

        // MARK: Cells

        private mutating func paint(row: Int) {
            self.paintCells(row: row)
            let target = self.new.lines[row]
            // Writing over half of a wide character changes its other half as well.
            if self.screen.lines[row].cells != target.cells { self.paintCells(row: row) }
            let last = self.new.cols - 1
            // The cell a wide character left empty comes about with the wrap.
            let spacer = target.cells[last].kind == HostScreen.Cell.spacerHead && self.screen.lines[row].cells[last] != target.cells[last]
            guard self.screen.lines[row].wrapped != target.wrapped || spacer else { return }
            if target.wrapped {
                self.wrap(row: row)
            } else {
                // Erasing to the end of the row takes the mark away; then that cell again.
                self.move(to: self.new.cols - 1, row)
                self.select(target.cells[self.new.cols - 1].style.erased)
                self.write("\u{1b}[K")
                self.paintCells(row: row)
            }
        }

        /// Sets the soft-wrap mark of `row` the way it comes about: the last character,
        /// then one more without moving the cursor, which lands on the next row (the
        /// server does the same, rule D-2). The next row is put right when its turn comes.
        private mutating func wrap(row: Int) {
            let cols = self.new.cols
            guard row + 1 < self.new.rows, row != self.screen.regionBottom, cols >= 2 else { return }
            if self.endOfRow(row) {
                let next = self.new.lines[row + 1].cells[0]
                if next.scalar != 0 {
                    self.put(row: row + 1, column: 0)
                } else {
                    self.select(next.style)
                    self.write(" ")
                }
            } else {
                // An empty last cell: a wide character did not fit there and went on.
                self.move(to: cols - 1, row)
                self.select(self.new.lines[row].cells[cols - 1].style)
                self.write("\u{3000}")
            }
            self.cursorUncertain = true
        }

        private mutating func paintCells(row: Int) {
            let target = self.new.lines[row]
            let current = self.screen.lines[row]
            let cols = self.new.cols
            var first: Int?
            var last = 0
            for column in 0..<cols
            where target.cells[column] != current.cells[column] || target.combining[column] != current.combining[column] {
                if first == nil { first = column }
                last = column
            }
            guard var first else { return }
            // Never start or stop inside a wide character, of the old or the new row.
            if first > 0,
                target.cells[first].kind == HostScreen.Cell.wideTail || current.cells[first].kind == HostScreen.Cell.wideTail
            {
                first -= 1
            }
            if last + 1 < cols,
                target.cells[last].kind == HostScreen.Cell.wideHead || current.cells[last].kind == HostScreen.Cell.wideHead
            {
                last += 1
            }
            // The end of the row, when it is erased cells of one rendition: one erase.
            var tail = cols
            let erased = target.cells[cols - 1]
            if erased.isEmpty {
                while tail > 0, target.cells[tail - 1] == erased, target.combining[tail - 1] == nil { tail -= 1 }
            }
            var column = first
            while column <= last {
                let cell = target.cells[column]
                if column >= tail {
                    self.move(to: column, row)
                    self.select(erased.style)
                    self.write("\u{1b}[K")
                    break
                }
                if cell.isEmpty {
                    var end = column + 1
                    while end <= last, end < tail, target.cells[end] == cell, target.combining[end] == nil { end += 1 }
                    self.move(to: column, row)
                    self.select(cell.style)
                    self.write("\u{1b}[\(end - column)X")
                    column = end
                } else if cell.kind == HostScreen.Cell.wideTail || cell.kind == HostScreen.Cell.spacerHead {
                    // Half a character without its head, or the cell a wide character
                    // left empty at the end of the row (`wrap` makes that): nothing to write.
                    column += 1
                } else {
                    self.move(to: column, row)
                    self.put(row: row, column: column)
                    column += cell.kind == HostScreen.Cell.wideHead ? 2 : 1
                }
            }
        }
    }
}
