import Foundation

/// A tiny terminal screen for the interop tests, so that they can assert on what the user
/// would see instead of on the escape sequences `mosh-server` happens to choose. It knows the
/// small repertoire a Mosh screen diff uses (cursor movement, erase, scroll regions, line
/// feeds, UTF-8 text) and ignores colors and modes. Not a terminal emulator: the app uses
/// libghostty-vt (TerminalCore), which MoshKit must not depend on.
struct TestScreen {
    private(set) var cols: Int
    private(set) var rows: Int
    private var grid: [[Character]]
    private var cursorX = 0
    private var cursorY = 0
    private var regionTop = 0
    private var regionBottom: Int
    private var wrapPending = false
    /// Sequences the model did not understand (a test can require this to stay empty).
    private(set) var unhandled: [String] = []

    private enum Mode {
        case ground
        case escape
        case csi
        case osc
        case oscEscape
        case charset
    }
    private var mode = Mode.ground
    private var parameters = ""
    private var utf8: [UInt8] = []
    private var utf8Remaining = 0

    init(cols: Int, rows: Int) {
        self.cols = cols
        self.rows = rows
        self.grid = Array(repeating: Array(repeating: " ", count: cols), count: rows)
        self.regionBottom = rows - 1
    }

    /// A new size. The contents are dropped: Mosh repaints after every size change.
    mutating func resize(cols: Int, rows: Int) {
        self = TestScreen(cols: cols, rows: rows)
    }

    /// The rows as text, without trailing blanks.
    var lines: [String] {
        self.grid.map { row in
            var text = String(row)
            while text.hasSuffix(" ") { text.removeLast() }
            return text
        }
    }

    var text: String { self.lines.joined(separator: "\n") }

    /// The last row that is not blank.
    var lastLine: String { self.lines.last { !$0.isEmpty } ?? "" }

    mutating func feed(_ bytes: some Sequence<UInt8>) {
        for byte in bytes { self.feed(byte) }
    }

    private mutating func feed(_ byte: UInt8) {
        switch self.mode {
        case .ground: self.ground(byte)
        case .escape: self.escape(byte)
        case .csi:
            if (0x40...0x7e).contains(byte) {
                self.csi(final: Character(UnicodeScalar(byte)))
                self.mode = .ground
            } else {
                self.parameters.append(Character(UnicodeScalar(byte)))
            }
        case .osc:
            if byte == 0x07 { self.mode = .ground } else if byte == 0x1b { self.mode = .oscEscape }
        case .oscEscape:
            self.mode = byte == 0x5c ? .ground : .osc
        case .charset:
            self.mode = .ground
        }
    }

    private mutating func ground(_ byte: UInt8) {
        if self.utf8Remaining > 0 {
            guard byte & 0xc0 == 0x80 else {
                self.utf8Remaining = 0
                self.ground(byte)
                return
            }
            self.utf8.append(byte)
            self.utf8Remaining -= 1
            if self.utf8Remaining == 0, let character = String(decoding: self.utf8, as: UTF8.self).first {
                self.put(character)
            }
            return
        }
        switch byte {
        case 0x1b: self.mode = .escape
        case 0x0d:
            self.cursorX = 0
            self.wrapPending = false
        case 0x0a, 0x0b, 0x0c: self.lineFeed()
        case 0x08:
            self.cursorX = max(0, self.cursorX - 1)
            self.wrapPending = false
        case 0x09: self.cursorX = min(self.cols - 1, (self.cursorX / 8 + 1) * 8)
        case 0x00...0x1f, 0x7f: break
        case 0x20...0x7e: self.put(Character(UnicodeScalar(byte)))
        case 0xc2...0xdf: self.startUTF8(byte, more: 1)
        case 0xe0...0xef: self.startUTF8(byte, more: 2)
        case 0xf0...0xf4: self.startUTF8(byte, more: 3)
        default: break
        }
    }

    private mutating func startUTF8(_ byte: UInt8, more: Int) {
        self.utf8 = [byte]
        self.utf8Remaining = more
    }

    private mutating func escape(_ byte: UInt8) {
        self.mode = .ground
        switch byte {
        case 0x5b:
            self.parameters = ""
            self.mode = .csi
        case 0x5d, 0x50, 0x5e, 0x5f: self.mode = .osc
        case 0x28, 0x29, 0x2a, 0x2b: self.mode = .charset
        case 0x4d:  // reverse index
            if self.cursorY == self.regionTop { self.scrollDown(1) } else { self.cursorY = max(0, self.cursorY - 1) }
        case 0x37, 0x38, 0x3d, 0x3e: break
        case 0x63: self = TestScreen(cols: self.cols, rows: self.rows)
        default: self.unhandled.append("ESC \(Character(UnicodeScalar(byte)))")
        }
    }

    private static func isWide(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first?.value else { return false }
        return (0x1100...0x115f).contains(scalar) || (0x2e80...0xa4cf).contains(scalar)
            || (0xac00...0xd7a3).contains(scalar) || (0xf900...0xfaff).contains(scalar)
            || (0xfe30...0xfe4f).contains(scalar) || (0xff00...0xff60).contains(scalar)
            || (0xffe0...0xffe6).contains(scalar) || (0x1f300...0x1faff).contains(scalar)
            || (0x20000...0x3fffd).contains(scalar)
    }

    private mutating func put(_ character: Character) {
        let width = Self.isWide(character) ? 2 : 1
        if self.wrapPending || self.cursorX + width > self.cols {
            self.cursorX = 0
            self.lineFeed()
        }
        self.wrapPending = false
        self.grid[self.cursorY][self.cursorX] = character
        if width == 2, self.cursorX + 1 < self.cols {
            // The second cell of a wide character holds nothing visible.
            self.grid[self.cursorY][self.cursorX + 1] = "\u{200b}"
        }
        self.cursorX += width
        if self.cursorX >= self.cols {
            self.cursorX = self.cols - 1
            self.wrapPending = true
        }
    }

    private mutating func lineFeed() {
        self.wrapPending = false
        if self.cursorY == self.regionBottom {
            self.scrollUp(1)
        } else if self.cursorY < self.rows - 1 {
            self.cursorY += 1
        }
    }

    private var blankRow: [Character] { Array(repeating: " ", count: self.cols) }

    private mutating func scrollUp(_ count: Int, from top: Int? = nil) {
        let top = top ?? self.regionTop
        guard top <= self.regionBottom else { return }
        for _ in 0..<min(count, self.regionBottom - top + 1) {
            self.grid.remove(at: top)
            self.grid.insert(self.blankRow, at: self.regionBottom)
        }
    }

    private mutating func scrollDown(_ count: Int, from top: Int? = nil) {
        let top = top ?? self.regionTop
        guard top <= self.regionBottom else { return }
        for _ in 0..<min(count, self.regionBottom - top + 1) {
            self.grid.remove(at: self.regionBottom)
            self.grid.insert(self.blankRow, at: top)
        }
    }

    private mutating func csi(final: Character) {
        if self.parameters.hasPrefix("?") || self.parameters.hasPrefix(">") || self.parameters.hasPrefix("=") {
            // Private modes (cursor visibility, mouse, bracketed paste, …): no effect on text.
            if !"hlmnrsu".contains(final) { self.unhandled.append("CSI \(self.parameters)\(final)") }
            return
        }
        let values = self.parameters.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
        func value(_ index: Int, default fallback: Int) -> Int {
            index < values.count && values[index] > 0 ? values[index] : fallback
        }
        self.wrapPending = false
        switch final {
        case "H", "f":
            self.cursorY = min(self.rows, value(0, default: 1)) - 1
            self.cursorX = min(self.cols, value(1, default: 1)) - 1
        case "A": self.cursorY = max(0, self.cursorY - value(0, default: 1))
        case "B", "e": self.cursorY = min(self.rows - 1, self.cursorY + value(0, default: 1))
        case "C", "a": self.cursorX = min(self.cols - 1, self.cursorX + value(0, default: 1))
        case "D": self.cursorX = max(0, self.cursorX - value(0, default: 1))
        case "G", "`": self.cursorX = min(self.cols, value(0, default: 1)) - 1
        case "d": self.cursorY = min(self.rows, value(0, default: 1)) - 1
        case "J":
            let kind = values.first ?? 0
            if kind == 2 || kind == 3 {
                self.grid = Array(repeating: self.blankRow, count: self.rows)
            } else if kind == 0 {
                for x in self.cursorX..<self.cols { self.grid[self.cursorY][x] = " " }
                for y in (self.cursorY + 1)..<max(self.cursorY + 1, self.rows) { self.grid[y] = self.blankRow }
            } else {
                for x in 0...self.cursorX { self.grid[self.cursorY][x] = " " }
                for y in 0..<self.cursorY { self.grid[y] = self.blankRow }
            }
        case "K":
            let kind = values.first ?? 0
            let range = kind == 0 ? self.cursorX..<self.cols : (kind == 1 ? 0..<(self.cursorX + 1) : 0..<self.cols)
            for x in range { self.grid[self.cursorY][x] = " " }
        case "X":
            for x in self.cursorX..<min(self.cols, self.cursorX + value(0, default: 1)) { self.grid[self.cursorY][x] = " " }
        case "L":
            if (self.regionTop...self.regionBottom).contains(self.cursorY) {
                self.scrollDown(value(0, default: 1), from: self.cursorY)
            }
        case "M":
            if (self.regionTop...self.regionBottom).contains(self.cursorY) {
                self.scrollUp(value(0, default: 1), from: self.cursorY)
            }
        case "S": self.scrollUp(value(0, default: 1))
        case "T": self.scrollDown(value(0, default: 1))
        case "@":
            for _ in 0..<min(value(0, default: 1), self.cols - self.cursorX) {
                self.grid[self.cursorY].removeLast()
                self.grid[self.cursorY].insert(" ", at: self.cursorX)
            }
        case "P":
            for _ in 0..<min(value(0, default: 1), self.cols - self.cursorX) {
                self.grid[self.cursorY].remove(at: self.cursorX)
                self.grid[self.cursorY].append(" ")
            }
        case "r":
            let top = value(0, default: 1) - 1
            let bottom = min(self.rows, value(1, default: self.rows)) - 1
            if top < bottom {
                self.regionTop = top
                self.regionBottom = bottom
            }
            self.cursorX = 0
            self.cursorY = 0
        case "m", "h", "l", "n", "c", "t", "q", "s", "u": break
        default: self.unhandled.append("CSI \(self.parameters)\(final)")
        }
    }
}
