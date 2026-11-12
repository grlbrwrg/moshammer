/// The client's own copy of one host state: the screen the server holds under a state
/// number, as far as its diffs can tell (`docs/mosh.md`, "Receiver"; ADR 0019).
///
/// A Mosh diff is a string of terminal escape bytes that turns the screen of its base state
/// into the screen of its new state. ``apply(_:)`` is the terminal emulator for exactly the
/// repertoire stock mosh-server 1.4.0 writes into diffs (rule D-1), so that a diff can be
/// applied to a base the terminal emulator of the app no longer shows; ``HostScreenDiff``
/// then writes the bytes that take the app's emulator from the screen it shows to the new
/// one. A sequence outside the repertoire makes ``apply(_:)`` return `false`: the receiver
/// then stops using the model until the next full repaint, and behaves as it did without.
///
/// Everything a later diff can depend on is part of the value: cells, cursor, pending wrap,
/// current rendition, scroll region, modes. Rows are copy-on-write arrays, so a copy of a
/// screen shares every row that was not written to since.
struct HostScreen: Equatable, Sendable {
    /// A rendition (SGR state). Colors: 0 is the default, `1 << 24 | index` a palette entry,
    /// `2 << 24 | rgb` a direct color.
    struct Style: Hashable, Sendable {
        static let bold: UInt16 = 1 << 0
        static let faint: UInt16 = 1 << 1
        static let italic: UInt16 = 1 << 2
        static let underline: UInt16 = 1 << 3
        static let blink: UInt16 = 1 << 4
        static let inverse: UInt16 = 1 << 5
        static let invisible: UInt16 = 1 << 6
        static let strikethrough: UInt16 = 1 << 7

        var foreground: UInt32 = 0
        var background: UInt32 = 0
        var attributes: UInt16 = 0

        static func palette(_ index: Int) -> UInt32 { 1 << 24 | UInt32(index & 0xff) }
        static func direct(_ red: Int, _ green: Int, _ blue: Int) -> UInt32 {
            2 << 24 | UInt32(red & 0xff) << 16 | UInt32(green & 0xff) << 8 | UInt32(blue & 0xff)
        }

        /// What an erased cell keeps of the rendition it was erased in: the background.
        var erased: Style { Style(background: self.background) }
    }

    struct Cell: Equatable, Sendable {
        static let narrow: UInt8 = 0
        /// The first cell of a character that takes two.
        static let wideHead: UInt8 = 1
        /// The second cell of such a character; it has no character of its own.
        static let wideTail: UInt8 = 2
        /// The last cell of a row that a wide character did not fit into (it went to
        /// the next row). Empty, but the emulator knows it: an erase of characters
        /// anywhere in the row erases it too.
        static let spacerHead: UInt8 = 3

        /// The character's first scalar; 0 for a cell nothing was written to (erased).
        var scalar: UInt32 = 0
        var style = Style()
        var kind: UInt8 = Cell.narrow

        var isEmpty: Bool { self.scalar == 0 && self.kind == Cell.narrow }
    }

    struct Row: Equatable, Sendable {
        var cells: ContiguousArray<Cell>
        /// Scalars that follow a cell's first one (combining marks, joiners), by column.
        var combining: [Int: [UInt32]] = [:]
        /// The text ran on into the next row (the emulator's soft-wrap mark).
        var wrapped = false

        init(cols: Int, style: Style = Style()) {
            self.cells = ContiguousArray(repeating: Cell(style: style), count: cols)
        }
    }

    /// Largest screen that is modelled. A size beyond this turns the model off.
    static let maxCells = 250_000
    /// At most this many scalars are kept after a cell's first one.
    static let maxCombining = 8

    private(set) var cols: Int
    private(set) var rows: Int
    var lines: [Row]
    var cursorX = 0
    var cursorY = 0
    /// The cursor stands on the last column after a character was written there: the next
    /// character goes to the next row.
    var wrapPending = false
    var style = Style()
    /// Scroll region, both inclusive.
    var regionTop = 0
    var regionBottom: Int
    /// DEC private modes that were set or reset explicitly and do not change how the
    /// repertoire is interpreted (cursor visibility 25, bracketed paste 2004, mouse
    /// reporting 1000…1006, …). Each is a switch of its own, also the mouse modes: which
    /// of several that are on counts is the emulator's business.
    var modes: [UInt16: Bool] = [:]
    var title: [UInt8]?
    var iconName: [UInt8]?
    /// The payload of the newest OSC 52 (after `52;`).
    var clipboard: [UInt8]?
    /// Diffs with a bell that led to this state. Only compared, never counted down.
    var bellCount: UInt64 = 0

    init(cols: Int, rows: Int) {
        self.cols = max(1, cols)
        self.rows = max(1, rows)
        self.lines = Array(repeating: Row(cols: self.cols), count: self.rows)
        self.regionBottom = self.rows - 1
    }

    static func isModelled(cols: Int, rows: Int) -> Bool {
        cols >= 1 && rows >= 1 && cols <= 4096 && rows <= 4096 && cols * rows <= Self.maxCells
    }

    /// What a size change leaves: an empty screen of the new size. Modes, titles, the
    /// clipboard and the bell count stay; the repaint that follows sets the rest (rule S-9).
    func resized(cols: Int, rows: Int) -> HostScreen {
        var screen = HostScreen(cols: cols, rows: rows)
        screen.modes = self.modes
        screen.title = self.title
        screen.iconName = self.iconName
        screen.clipboard = self.clipboard
        screen.bellCount = self.bellCount
        return screen
    }

    /// The value of an independent mode, set explicitly or by default.
    func mode(_ number: UInt16) -> Bool {
        self.modes[number] ?? Self.defaultModes.contains(number)
    }

    /// Modes that are on in a terminal nobody touched.
    static let defaultModes: Set<UInt16> = [7, 25]
    /// Modes that change what the other sequences mean (column mode, origin, wrap, margins,
    /// alternate screens, grapheme clustering). The server keeps those to itself; if one
    /// ever arrives the model does not pretend to know.
    static let unmodelledModes: Set<UInt16> = [2, 3, 6, 7, 45, 47, 69, 95, 1047, 1048, 1049, 2027]

    /// Whether a terminal in this state shows what one in `other` shows: the same cells,
    /// cursor position, rendition, scroll region and modes, and `other`'s titles and
    /// clipboard where it has any. Not compared: soft-wrap marks and the wait to wrap
    /// (not visible, and not always something a diff can bring about), the bell count,
    /// and whether an empty last cell is one a wide character left behind.
    func shows(_ other: HostScreen) -> Bool {
        guard self.cols == other.cols, self.rows == other.rows, self.cursorX == other.cursorX,
            self.cursorY == other.cursorY, self.style == other.style, self.regionTop == other.regionTop,
            self.regionBottom == other.regionBottom
        else { return false }
        if let title = other.title, title != self.title { return false }
        if let icon = other.iconName, icon != self.iconName { return false }
        if let clipboard = other.clipboard, clipboard != self.clipboard { return false }
        if self.modes != other.modes {
            for number in Set(self.modes.keys).union(other.modes.keys) where self.mode(number) != other.mode(number) {
                return false
            }
        }
        for (mine, theirs) in zip(self.lines, other.lines) where mine != theirs {
            guard mine.combining == theirs.combining else { return false }
            if mine.cells == theirs.cells { continue }
            for (a, b) in zip(mine.cells, theirs.cells) where a != b {
                let empty = { (cell: Cell) in cell.scalar == 0 && (cell.kind == Cell.narrow || cell.kind == Cell.spacerHead) }
                guard empty(a), empty(b), a.style == b.style else { return false }
            }
        }
        return true
    }

    // MARK: For prediction (ADR 0020)

    /// A cell that shows nothing: never written to, or a space.
    static func isBlank(_ cell: Cell) -> Bool {
        (cell.scalar == 0 || cell.scalar == 0x20) && (cell.kind == Cell.narrow || cell.kind == Cell.spacerHead)
    }

    /// Puts `cell` at a position, as a guess laid over the screen. Like a write there,
    /// the other half of a wide character that is overwritten becomes empty; the second
    /// half of a wide character is expected right after its first.
    mutating func place(_ cell: Cell, row: Int, column: Int) {
        guard row >= 0, row < self.rows, column >= 0, column < self.cols else { return }
        let old = self.lines[row].cells[column]
        if old.kind == Cell.wideHead, column + 1 < self.cols, self.lines[row].cells[column + 1].kind == Cell.wideTail {
            self.lines[row].cells[column + 1] = Cell(style: old.style.erased)
        } else if old.kind == Cell.wideTail, cell.kind != Cell.wideTail, column > 0,
            self.lines[row].cells[column - 1].kind == Cell.wideHead
        {
            self.lines[row].cells[column - 1] = Cell(style: old.style.erased)
            self.lines[row].combining[column - 1] = nil
        }
        self.lines[row].cells[column] = cell
        if !self.lines[row].combining.isEmpty { self.lines[row].combining[column] = nil }
    }

    // MARK: Text for tests and diagnostics

    /// The rows as text without trailing blanks (erased cells read as spaces).
    var text: [String] {
        self.lines.map { row in
            var scalars = String.UnicodeScalarView()
            for (column, cell) in row.cells.enumerated() where cell.kind != Cell.wideTail {
                scalars.append(Unicode.Scalar(cell.scalar == 0 ? 0x20 : cell.scalar) ?? " ")
                for extra in row.combining[column] ?? [] {
                    if let scalar = Unicode.Scalar(extra) { scalars.append(scalar) }
                }
            }
            var line = String(scalars)
            while line.hasSuffix(" ") { line.removeLast() }
            return line
        }
    }

    // MARK: Applying a diff

    /// Applies the terminal bytes of a diff. Returns `false` when they hold anything outside
    /// the modelled repertoire (or end inside a sequence); the screen is then of no use.
    mutating func apply(_ bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBufferPointer { self.apply($0) }
    }

    mutating func apply(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        var index = 0
        let count = bytes.count
        while index < count {
            let byte = bytes[index]
            if byte >= 0x20, byte < 0x7f {
                self.put(UInt32(byte), width: 1)
                index += 1
                continue
            }
            switch byte {
            case 0x1b:
                guard index + 1 < count else { return false }
                switch bytes[index + 1] {
                case 0x5b:
                    guard let next = self.controlSequence(bytes, from: index + 2) else { return false }
                    index = next
                case 0x5d:
                    guard let next = self.operatingSystemCommand(bytes, from: index + 2) else { return false }
                    index = next
                default:
                    return false
                }
            case 0x07:
                self.bellCount &+= 1
                index += 1
            case 0x0a:
                self.lineFeed()
                index += 1
            case 0x0d:
                self.cursorX = 0
                self.wrapPending = false
                index += 1
            case 0x08:
                self.cursorX = max(0, self.cursorX - 1)
                self.wrapPending = false
                index += 1
            case 0xc2...0xf4:
                let length = byte < 0xe0 ? 2 : (byte < 0xf0 ? 3 : 4)
                guard index + length <= count else { return false }
                var scalar = UInt32(byte) & (length == 2 ? 0x1f : (length == 3 ? 0x0f : 0x07))
                for offset in 1..<length {
                    let next = bytes[index + offset]
                    guard next & 0xc0 == 0x80 else { return false }
                    scalar = scalar << 6 | UInt32(next & 0x3f)
                }
                // Overlong forms, surrogates, C1 controls: not something a screen holds.
                let minimum: UInt32 = length == 2 ? 0x80 : (length == 3 ? 0x800 : 0x10000)
                guard scalar >= minimum, scalar >= 0xa0, Unicode.Scalar(scalar) != nil else { return false }
                self.put(scalar, width: CharacterWidth.width(scalar))
                index += length
            default:
                return false
            }
        }
        return true
    }

    private mutating func lineFeed() {
        self.wrapPending = false
        if self.cursorY == self.regionBottom {
            self.scrollUp()
        } else if self.cursorY < self.rows - 1 {
            self.cursorY += 1
        }
    }

    /// The region moves up by one row; the new bottom row is erased in the current rendition.
    private mutating func scrollUp() {
        self.lines.remove(at: self.regionTop)
        self.lines.insert(Row(cols: self.cols, style: self.style.erased), at: self.regionBottom)
    }

    private mutating func put(_ scalar: UInt32, width: Int) {
        if width == 0 {
            // Joins the character before the cursor.
            var column = self.wrapPending ? self.cursorX : self.cursorX - 1
            guard column >= 0 else { return }
            if self.lines[self.cursorY].cells[column].kind == Cell.wideTail, column > 0 { column -= 1 }
            guard self.lines[self.cursorY].cells[column].scalar != 0 else { return }
            var extras = self.lines[self.cursorY].combining[column] ?? []
            guard extras.count < Self.maxCombining else { return }
            extras.append(scalar)
            self.lines[self.cursorY].combining[column] = extras
            return
        }
        guard width <= self.cols else { return }
        if self.wrapPending || self.cursorX + width > self.cols {
            if !self.wrapPending {
                // A wide character that does not fit: the last cell stays empty.
                self.overwrite(column: self.cursorX, with: Cell(style: self.style.erased, kind: Cell.spacerHead))
            }
            self.lines[self.cursorY].wrapped = true
            self.cursorX = 0
            self.lineFeed()
        }
        self.wrapPending = false
        if width == 2 {
            self.overwrite(column: self.cursorX, with: Cell(scalar: scalar, style: self.style, kind: Cell.wideHead))
            self.overwrite(column: self.cursorX + 1, with: Cell(scalar: 0, style: self.style, kind: Cell.wideTail))
            // The tail's own overwrite must not have taken the head apart again.
            self.lines[self.cursorY].cells[self.cursorX] = Cell(scalar: scalar, style: self.style, kind: Cell.wideHead)
        } else {
            self.overwrite(column: self.cursorX, with: Cell(scalar: scalar, style: self.style))
        }
        self.cursorX += width
        if self.cursorX >= self.cols {
            self.cursorX = self.cols - 1
            self.wrapPending = true
        }
    }

    /// Writes one cell of the cursor's row. The other half of a wide character that is
    /// overwritten becomes empty, erased in the current rendition.
    private mutating func overwrite(column: Int, with cell: Cell) {
        let old = self.lines[self.cursorY].cells[column]
        if old.kind == Cell.wideHead, column + 1 < self.cols {
            self.lines[self.cursorY].cells[column + 1] = Cell(style: self.style.erased)
        } else if old.kind == Cell.wideTail, column > 0 {
            self.lines[self.cursorY].cells[column - 1] = Cell(style: self.style.erased)
            self.lines[self.cursorY].combining[column - 1] = nil
        }
        self.lines[self.cursorY].cells[column] = cell
        if !self.lines[self.cursorY].combining.isEmpty { self.lines[self.cursorY].combining[column] = nil }
    }

    private mutating func erase(row: Int, columns: Range<Int>) {
        guard !columns.isEmpty else { return }
        let blank = Cell(style: self.style.erased)
        let saved = self.cursorY
        self.cursorY = row
        for column in columns { self.overwrite(column: column, with: blank) }
        self.cursorY = saved
        if columns.upperBound == self.cols { self.lines[row].wrapped = false }
    }

    /// `ESC [` … final byte. Returns the index after the sequence, or `nil` when it is
    /// incomplete or not modelled.
    private mutating func controlSequence(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        var index = start
        var isPrivate = false
        if index < bytes.count, bytes[index] == 0x3f {
            isPrivate = true
            index += 1
        }
        var parameters: [Int] = []
        var current: Int?
        var final: UInt8?
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            if byte >= 0x30, byte <= 0x39 {
                let value = (current ?? 0) * 10 + Int(byte - 0x30)
                guard value <= 1_000_000 else { return nil }
                current = value
            } else if byte == 0x3b {
                parameters.append(current ?? 0)
                current = nil
                guard parameters.count <= 32 else { return nil }
            } else if byte >= 0x40, byte <= 0x7e {
                final = byte
                break
            } else {
                // Intermediate bytes, other private markers, sub-parameters.
                return nil
            }
        }
        guard let final else { return nil }
        if let current { parameters.append(current) }
        func parameter(_ position: Int, default fallback: Int) -> Int {
            position < parameters.count && parameters[position] > 0 ? parameters[position] : fallback
        }

        if isPrivate {
            guard final == 0x68 || final == 0x6c, !parameters.isEmpty else { return nil }
            for value in parameters {
                guard value > 0, value <= Int(UInt16.max), self.setMode(UInt16(value), final == 0x68) else { return nil }
            }
            return index
        }

        switch final {
        case 0x48, 0x66:  // H, f: cursor position
            self.cursorY = min(self.rows, parameter(0, default: 1)) - 1
            self.cursorX = min(self.cols, parameter(1, default: 1)) - 1
            self.wrapPending = false
        case 0x41:  // A
            self.cursorY = max(0, self.cursorY - parameter(0, default: 1))
            self.wrapPending = false
        case 0x42:  // B
            self.cursorY = min(self.rows - 1, self.cursorY + parameter(0, default: 1))
            self.wrapPending = false
        case 0x43:  // C
            self.cursorX = min(self.cols - 1, self.cursorX + parameter(0, default: 1))
            self.wrapPending = false
        case 0x44:  // D
            self.cursorX = max(0, self.cursorX - parameter(0, default: 1))
            self.wrapPending = false
        case 0x47:  // G
            self.cursorX = min(self.cols, parameter(0, default: 1)) - 1
            self.wrapPending = false
        case 0x64:  // d
            self.cursorY = min(self.rows, parameter(0, default: 1)) - 1
            self.wrapPending = false
        case 0x4b:  // K: erase in line
            switch parameters.first ?? 0 {
            case 0: self.erase(row: self.cursorY, columns: self.cursorX..<self.cols)
            case 1: self.erase(row: self.cursorY, columns: 0..<(self.cursorX + 1))
            case 2: self.erase(row: self.cursorY, columns: 0..<self.cols)
            default: return nil
            }
            self.wrapPending = false
        case 0x58:  // X: erase characters
            self.erase(row: self.cursorY, columns: self.cursorX..<min(self.cols, self.cursorX + parameter(0, default: 1)))
            // The app's emulator drops the row's soft-wrap mark on any erase of
            // characters, wherever it ends, and with it the cell a wide character left
            // empty at the end of the row (observed; `MoshScreenEngineTests`).
            self.lines[self.cursorY].wrapped = false
            if self.lines[self.cursorY].cells[self.cols - 1].kind == Cell.spacerHead {
                self.lines[self.cursorY].cells[self.cols - 1] = Cell(style: self.style.erased)
            }
            self.wrapPending = false
        case 0x4a:  // J: erase in display
            switch parameters.first ?? 0 {
            case 0:
                self.erase(row: self.cursorY, columns: self.cursorX..<self.cols)
                for row in (self.cursorY + 1)..<max(self.cursorY + 1, self.rows) {
                    self.lines[row] = Row(cols: self.cols, style: self.style.erased)
                }
            case 2:
                for row in 0..<self.rows { self.lines[row] = Row(cols: self.cols, style: self.style.erased) }
            default: return nil
            }
            self.wrapPending = false
        case 0x6d:  // m
            guard self.selectRendition(parameters) else { return nil }
        case 0x72:  // r: scroll region, and the cursor goes home
            let top = parameter(0, default: 1) - 1
            let bottom = min(self.rows, parameter(1, default: self.rows)) - 1
            if top < bottom {
                self.regionTop = top
                self.regionBottom = bottom
            } else if self.rows == 1 || (parameters.allSatisfy { $0 == 0 }) {
                self.regionTop = 0
                self.regionBottom = self.rows - 1
            } else {
                return nil
            }
            self.cursorX = 0
            self.cursorY = 0
            self.wrapPending = false
        default:
            return nil
        }
        return index
    }

    private mutating func setMode(_ number: UInt16, _ on: Bool) -> Bool {
        if Self.unmodelledModes.contains(number) { return false }
        self.modes[number] = on
        return true
    }

    private mutating func selectRendition(_ parameters: [Int]) -> Bool {
        if parameters.isEmpty {
            self.style = Style()
            return true
        }
        var index = 0
        while index < parameters.count {
            let value = parameters[index]
            index += 1
            switch value {
            case 0: self.style = Style()
            case 1: self.style.attributes |= Style.bold
            case 2: self.style.attributes |= Style.faint
            case 3: self.style.attributes |= Style.italic
            case 4: self.style.attributes |= Style.underline
            case 5: self.style.attributes |= Style.blink
            case 7: self.style.attributes |= Style.inverse
            case 8: self.style.attributes |= Style.invisible
            case 9: self.style.attributes |= Style.strikethrough
            case 22: self.style.attributes &= ~(Style.bold | Style.faint)
            case 23: self.style.attributes &= ~Style.italic
            case 24: self.style.attributes &= ~Style.underline
            case 25: self.style.attributes &= ~Style.blink
            case 27: self.style.attributes &= ~Style.inverse
            case 28: self.style.attributes &= ~Style.invisible
            case 29: self.style.attributes &= ~Style.strikethrough
            case 30...37: self.style.foreground = Style.palette(value - 30)
            case 39: self.style.foreground = 0
            case 40...47: self.style.background = Style.palette(value - 40)
            case 49: self.style.background = 0
            case 90...97: self.style.foreground = Style.palette(value - 90 + 8)
            case 100...107: self.style.background = Style.palette(value - 100 + 8)
            case 38, 48:
                guard index < parameters.count else { return false }
                let color: UInt32
                if parameters[index] == 5, index + 1 < parameters.count, parameters[index + 1] <= 255 {
                    color = Style.palette(parameters[index + 1])
                    index += 2
                } else if parameters[index] == 2, index + 3 < parameters.count,
                    parameters[(index + 1)...(index + 3)].allSatisfy({ $0 <= 255 })
                {
                    color = Style.direct(parameters[index + 1], parameters[index + 2], parameters[index + 3])
                    index += 4
                } else {
                    return false
                }
                if value == 38 { self.style.foreground = color } else { self.style.background = color }
            default:
                return false
            }
        }
        return true
    }

    /// `ESC ]` … BEL or ST. Titles and the clipboard; anything else is not modelled.
    private mutating func operatingSystemCommand(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        var end = start
        var next: Int?
        while end < bytes.count {
            if bytes[end] == 0x07 {
                next = end + 1
                break
            }
            if bytes[end] == 0x1b {
                guard end + 1 < bytes.count, bytes[end + 1] == 0x5c else { return nil }
                next = end + 2
                break
            }
            end += 1
        }
        guard let next, let separator = (start..<end).first(where: { bytes[$0] == 0x3b }) else { return nil }
        let payload = Array(UnsafeBufferPointer(rebasing: bytes[(separator + 1)..<end]))
        guard payload.count <= 1 << 20 else { return nil }
        switch Array(UnsafeBufferPointer(rebasing: bytes[start..<separator])) {
        case [0x30]:
            self.title = payload
            self.iconName = payload
        case [0x31]: self.iconName = payload
        case [0x32]: self.title = payload
        case [0x35, 0x32]: self.clipboard = payload
        default: return nil
        }
        return next
    }
}
