import Foundation
import Testing

@testable import MoshKit

/// Random terminal output in the repertoire of a Mosh diff (rule D-1), for the property tests
/// of ``HostScreen`` and ``HostScreenDiff`` and for the receiver tests.
enum ScreenScript {
    static let samples: [String] = [
        "a", "b", "Z", "0", " ", "~", "é", "ß", "─", "│", "█", "→", "漢", "字", "한", "😀", "🇩", "🇪", "e\u{301}", "👍🏽",
        "❤\u{fe0f}", "\u{e0b0}",
    ]

    static func style(_ generator: inout SeededGenerator) -> String {
        var codes = ["0"]
        for code in [1, 2, 3, 4, 5, 7, 8, 9] where Int.random(in: 0..<6, using: &generator) == 0 { codes.append(String(code)) }
        switch Int.random(in: 0..<5, using: &generator) {
        case 0: codes.append("38;5;\(Int.random(in: 0...255, using: &generator))")
        case 1: codes.append("38;2;\(Int.random(in: 0...255, using: &generator));7;200")
        case 2: codes.append(String(Int.random(in: 30...37, using: &generator)))
        default: break
        }
        switch Int.random(in: 0..<5, using: &generator) {
        case 0: codes.append("48;5;\(Int.random(in: 0...255, using: &generator))")
        case 1: codes.append("48;2;1;\(Int.random(in: 0...255, using: &generator));3")
        case 2: codes.append(String(Int.random(in: 100...107, using: &generator)))
        default: break
        }
        return "\u{1b}[" + codes.joined(separator: ";") + "m"
    }

    /// One step of output for a screen of `cols` x `rows`.
    static func step(cols: Int, rows: Int, _ generator: inout SeededGenerator) -> [UInt8] {
        var text = ""
        func position() -> String {
            "\u{1b}[\(Int.random(in: 1...rows, using: &generator));\(Int.random(in: 1...cols, using: &generator))H"
        }
        switch Int.random(in: 0..<26, using: &generator) {
        case 0...7:
            for _ in 0..<Int.random(in: 1...30, using: &generator) {
                text += self.samples[Int.random(in: 0..<self.samples.count, using: &generator)]
            }
        case 8, 9: text = position()
        case 10: text = "\r\n"
        case 11: text = String(repeating: "\n", count: Int.random(in: 1...3, using: &generator))
        case 12: text = "\u{1b}[K"
        case 13: text = "\u{1b}[\(Int.random(in: 1...12, using: &generator))X"
        case 14, 15: text = self.style(&generator)
        case 16:
            // What the server scrolls with: a region, line feeds at its bottom, the region off.
            let bottom = Int.random(in: 2...rows, using: &generator)
            text = "\u{1b}[0m\u{1b}[1;\(bottom)r\u{1b}[\(bottom);1H"
            text += String(repeating: "\n", count: Int.random(in: 1...min(bottom, 5), using: &generator))
            text += "\u{1b}[r" + position()
        case 17: text = "\u{1b}[\(rows);1H" + String(repeating: "\r\n", count: Int.random(in: 1...rows, using: &generator))
        case 18: text = Int.random(in: 0..<8, using: &generator) == 0 ? "\u{1b}[0m\u{1b}[H\u{1b}[2J" : "\u{1b}[H"
        case 19:
            let mode = [25, 2004, 1004, 5, 1000, 1002, 1003, 1005, 1006, 1015, 1][Int.random(in: 0..<11, using: &generator)]
            text = "\u{1b}[?\(mode)\(Bool.random(using: &generator) ? "h" : "l")"
        case 20: text = "\u{1b}]\(Int.random(in: 0...2, using: &generator));title \(Int.random(in: 0..<4, using: &generator))\u{7}"
        case 21: text = "\u{7}"
        case 22: text = "\u{1b}]52;c;\(["YQ==", "Yg==", "Yw=="][Int.random(in: 0..<3, using: &generator)])\u{7}"
        case 23:
            // To the last column and on, as the server writes a row that runs into the next.
            let row = Int.random(in: 1...rows, using: &generator)
            text = "\u{1b}[\(row);\(cols)H" + ["x", "y", "漢", "ab", "😀z"][Int.random(in: 0..<5, using: &generator)]
        case 24: text = "\u{1b}[\(Int.random(in: 1...rows, using: &generator));\(max(1, cols - 1))H" + "字x"
        default: text = "\u{8}"
        }
        return Array(text.utf8)
    }

    static func screen(cols: Int, rows: Int, steps: Int, _ generator: inout SeededGenerator) -> HostScreen {
        var screen = HostScreen(cols: cols, rows: rows)
        for _ in 0..<steps { precondition(screen.apply(self.step(cols: cols, rows: rows, &generator))) }
        return screen
    }
}

extension HostScreen {
    /// Applies terminal bytes that the model must understand.
    mutating func feed(_ bytes: [UInt8], sourceLocation: SourceLocation = #_sourceLocation) {
        let understood = self.apply(bytes)
        #expect(understood, "the screen model refused the bytes", sourceLocation: sourceLocation)
    }

    /// Where two screens differ, in a few lines.
    func differences(from other: HostScreen) -> String {
        var lines: [String] = []
        if (self.cols, self.rows) != (other.cols, other.rows) { lines.append("size") }
        for (index, pair) in zip(self.lines, other.lines).enumerated() where pair.0 != pair.1 {
            func show(_ row: Row) -> String {
                row.cells.map { "\($0.scalar == 0 ? "_" : String(UnicodeScalar($0.scalar)!))\($0.kind)\($0.style == Style() ? "" : "s")" }.joined(separator: " ")
                    + (row.wrapped ? " wrapped" : "") + (row.combining.isEmpty ? "" : " \(row.combining)")
            }
            lines.append("row \(index): [\(show(pair.0))] | [\(show(pair.1))]")
        }
        if (self.cursorX, self.cursorY, self.wrapPending) != (other.cursorX, other.cursorY, other.wrapPending) {
            lines.append("cursor \(self.cursorX),\(self.cursorY) \(self.wrapPending) | \(other.cursorX),\(other.cursorY) \(other.wrapPending)")
        }
        if self.style != other.style { lines.append("rendition") }
        if (self.regionTop, self.regionBottom) != (other.regionTop, other.regionBottom) { lines.append("region") }
        if self.canonical.modes != other.canonical.modes { lines.append("modes") }
        if self.title != other.title || self.iconName != other.iconName { lines.append("titles") }
        if self.clipboard != other.clipboard { lines.append("clipboard") }
        return lines.prefix(8).joined(separator: "\n")
    }

    /// For comparisons: modes at their default are the same as modes never set, how often
    /// the bell rang on the way is not part of the screen, and the empty cell a wide
    /// character left at the end of a row is an empty cell (the differ can only make a
    /// wrapped row end in an empty cell that way).
    var canonical: HostScreen {
        var copy = self
        copy.bellCount = 0
        copy.modes = copy.modes.filter { $0.value != HostScreen.defaultModes.contains($0.key) }
        for row in copy.lines.indices where copy.lines[row].cells[copy.cols - 1].kind == Cell.spacerHead {
            copy.lines[row].cells[copy.cols - 1].kind = Cell.narrow
        }
        return copy
    }
}

@Suite struct HostScreenTests {
    func screen(_ text: String, cols: Int = 10, rows: Int = 4) -> HostScreen {
        var screen = HostScreen(cols: cols, rows: rows)
        screen.feed(Array(text.utf8))
        return screen
    }

    // MARK: The emulator

    @Test func textWrapsAndScrollsLikeATerminal() {
        var screen = self.screen("abcdefghijKLM")
        #expect(screen.text == ["abcdefghij", "KLM", "", ""])
        #expect(screen.lines[0].wrapped)
        #expect((screen.cursorX, screen.cursorY) == (3, 1))
        // The last column leaves the cursor waiting; a position ends that.
        screen.feed(Array("\u{1b}[4;10HX".utf8))
        #expect(screen.wrapPending)
        screen.feed(Array("\u{1b}[4;10HXY".utf8))
        #expect(screen.text == ["KLM", "", "         X", "Y"])
        screen.feed(Array("\r\n\r\nend".utf8))
        #expect(screen.text == ["         X", "Y", "", "end"])
    }

    @Test func theServersScrollMovesOnlyTheRegion() {
        var screen = self.screen("1\r\n2\r\n3\r\nstatus")
        screen.feed(Array("\u{1b}[0m\u{1b}[1;3r\u{1b}[3;1H\n\n\u{1b}[r\u{1b}[2;1Hnew".utf8))
        #expect(screen.text == ["3", "new", "", "status"])
        #expect((screen.regionTop, screen.regionBottom) == (0, 3))
    }

    @Test func erasingKeepsTheBackgroundOnly() {
        var screen = self.screen("abcdef\u{1b}[1;3H\u{1b}[0;1;48;5;4m\u{1b}[2X\u{1b}[1;6H\u{1b}[K")
        #expect(screen.text == ["ab  e", "", "", ""])
        let erased = screen.lines[0].cells[2]
        #expect(erased.isEmpty)
        #expect(erased.style == HostScreen.Style(background: HostScreen.Style.palette(4)))
        #expect(screen.lines[0].cells[9].style.background == HostScreen.Style.palette(4))
        screen.feed(Array("\u{1b}[0m\u{1b}[H\u{1b}[2J".utf8))
        #expect(screen == { var blank = HostScreen(cols: 10, rows: 4); blank.bellCount = screen.bellCount; return blank }())
    }

    @Test func renditionsAreParsedAsTheServerWritesThem() {
        let screen = self.screen("\u{1b}[0;1;3;4;5;7;38;5;200;48;2;9;8;7mx\u{1b}[0;38;5;9my\u{1b}[0mz")
        let first = screen.lines[0].cells[0].style
        #expect(first.attributes == HostScreen.Style.bold | HostScreen.Style.italic | HostScreen.Style.underline | HostScreen.Style.blink | HostScreen.Style.inverse)
        #expect(first.foreground == HostScreen.Style.palette(200))
        #expect(first.background == HostScreen.Style.direct(9, 8, 7))
        #expect(screen.lines[0].cells[1].style == HostScreen.Style(foreground: HostScreen.Style.palette(9)))
        #expect(screen.lines[0].cells[2].style == HostScreen.Style())
    }

    @Test func charactersTakeTheCellsTheServerCounts() {
        // Wide, combining, a flag as two single cells, an emoji with a modifier.
        let screen = self.screen("a漢b e\u{301}x🇩🇪y😀z", cols: 20)
        #expect(screen.text[0] == "a漢b e\u{301}x🇩🇪y😀z")
        #expect(screen.lines[0].cells[1].kind == HostScreen.Cell.wideHead)
        #expect(screen.lines[0].cells[2].kind == HostScreen.Cell.wideTail)
        #expect(screen.lines[0].combining[5] == [0x301])
        // a 漢漢 b _ e x D E y 😀😀 z: 13 cells.
        #expect(screen.cursorX == 13)
        // A wide character that does not fit goes to the next row and leaves a blank.
        let wrapped = self.screen("123456789漢", cols: 10)
        #expect(wrapped.text == ["123456789", "漢", "", ""])
        #expect(wrapped.lines[0].wrapped)
        // Writing over half of a wide character removes the other half.
        let halved = self.screen("漢字\u{1b}[1;2Hx")
        #expect(halved.text[0] == " x字")
    }

    @Test func modesTitlesBellAndClipboardAreState() {
        var screen = self.screen("\u{1b}[?25l\u{1b}[?2004h\u{1b}[?1000h\u{1b}[?1003h\u{1b}[?1006h\u{1b}]0;both\u{7}\u{1b}]2;title\u{7}\u{7}\u{1b}]52;c;YQ==\u{7}")
        #expect(!screen.mode(25))
        #expect(screen.mode(2004))
        #expect(screen.mode(1000) && screen.mode(1003) && screen.mode(1006))
        #expect(screen.title == Array("title".utf8))
        #expect(screen.iconName == Array("both".utf8))
        #expect(screen.bellCount == 1)
        #expect(screen.clipboard == Array("c;YQ==".utf8))
        // What a repaint ends with.
        screen.feed(Array("\u{1b}[?25h\u{1b}[?1003l\u{1b}[?1002l\u{1b}[?1001l\u{1b}[?1000l\u{1b}[?1015l\u{1b}[?1006l\u{1b}[?1005l".utf8))
        #expect(screen.mode(25))
        #expect(!screen.mode(1000) && !screen.mode(1003) && !screen.mode(1006))
    }

    @Test(arguments: [
        "\u{1b}[2L", "\u{1b}[3M", "\u{1b}[2S", "\u{1b}[4h", "\u{1b}[?6h", "\u{1b}[?1049h", "\u{1b}[?7l", "\u{1b}M", "\u{1b}7",
        "\u{1b}[1 q", "\u{1b}]8;;http://x\u{7}", "\u{1b}[38;5m", "\u{1b}[58;5;1m", "\u{1b}[", "\u{1b}]0;no end", "\u{9}",
        "\u{1b}[>c", "\u{1b}P1$r\u{1b}\\", "\u{1b}[1;2;3", "\u{1b}[1J",
    ])
    func whatTheServerNeverSendsIsNotGuessed(sequence: String) {
        var screen = HostScreen(cols: 10, rows: 4)
        let understood = screen.apply(Array(("ok" + sequence).utf8))
        #expect(!understood)
    }

    @Test func malformedTextIsRefused() {
        for bytes in [[0xc3], [0xe2, 0x82], [0xc0, 0xaf], [0xed, 0xa0, 0x80], [0xff], [0x80], [0xc2, 0x85], [0xf4, 0x90, 0x80, 0x80]] as [[UInt8]] {
            var screen = HostScreen(cols: 10, rows: 4)
            let understood = screen.apply(bytes)
            #expect(!understood, "\(bytes)")
        }
    }

    @Test func randomBytesNeverCrash() {
        var generator = SeededGenerator(seed: 99)
        let alphabet: [UInt8] = [0x1b, 0x5b, 0x5d, 0x3b, 0x3f, 0x30, 0x39, 0x48, 0x4b, 0x6d, 0x72, 0x58, 0x4a, 0x68, 0x6c, 0x07, 0x0a, 0x0d, 0x41, 0xe6, 0xbc, 0xa2, 0xf0, 0x9f]
        for _ in 0..<3000 {
            var screen = HostScreen(cols: Int.random(in: 1...12, using: &generator), rows: Int.random(in: 1...5, using: &generator))
            let bytes = (0..<Int.random(in: 0...40, using: &generator)).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &generator)] }
            _ = screen.apply(bytes)
            #expect(screen.lines.count == screen.rows)
            #expect(screen.lines.allSatisfy { $0.cells.count == screen.cols })
            #expect(screen.cursorX < screen.cols && screen.cursorY < screen.rows)
        }
    }

    @Test func sizesBeyondTheLimitAreNotModelled() {
        #expect(HostScreen.isModelled(cols: 200, rows: 60))
        #expect(!HostScreen.isModelled(cols: 5000, rows: 2))
        #expect(!HostScreen.isModelled(cols: 1000, rows: 1000))
        #expect(!HostScreen.isModelled(cols: 0, rows: 10))
    }

    // MARK: The differ

    /// The property the receiver rests on: our diff, applied to the old screen, gives the
    /// new one, cell for cell and with cursor, rendition, modes, titles and wrap marks.
    @Test(arguments: [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12] as [UInt64])
    func theDiffOfTwoScreensTurnsOneIntoTheOther(seed: UInt64) {
        var generator = SeededGenerator(seed: seed)
        for round in 0..<60 {
            let cols = [2, 3, 7, 20, 80][Int.random(in: 0..<5, using: &generator)]
            let rows = [2, 3, 6, 24][Int.random(in: 0..<4, using: &generator)]
            let old = ScreenScript.screen(cols: cols, rows: rows, steps: Int.random(in: 0...60, using: &generator), &generator)
            // A later state of the same screen, or a screen that has nothing to do with it.
            var new = old
            if Int.random(in: 0..<4, using: &generator) == 0 {
                new = ScreenScript.screen(cols: cols, rows: rows, steps: Int.random(in: 0...60, using: &generator), &generator)
                new.title = old.title
                new.iconName = old.iconName
                new.clipboard = old.clipboard
            } else {
                for _ in 0..<Int.random(in: 0...12, using: &generator) {
                    new.feed(ScreenScript.step(cols: cols, rows: rows, &generator))
                }
            }
            let (diff, exact) = HostScreenDiff.checked(from: old, to: new)
            #expect(exact, "seed \(seed) round \(round): the differ's own check")
            var result = old
            result.feed(diff)
            #expect(
                result.canonical == new.canonical,
                Comment(rawValue: "seed \(seed) round \(round), \(cols)x\(rows)\n\(result.differences(from: new))\nfrom: \(old.text) diff: \(String(decoding: diff, as: UTF8.self).debugDescription)"))
            #expect(HostScreenDiff.bytes(from: new, to: new).isEmpty)
            // A repaint needs nothing of the old cells.
            var repainted = ScreenScript.screen(cols: cols, rows: rows, steps: 20, &generator)
            repainted.title = old.title
            repainted.iconName = old.iconName
            repainted.clipboard = old.clipboard
            repainted.modes = old.modes
            repainted.feed(HostScreenDiff.bytes(from: old, to: new, repaint: true))
            #expect(repainted.canonical == new.canonical, "repaint, seed \(seed) round \(round)")
        }
    }

    @Test func aNewSizeIsARepaintLikeTheServers() {
        let old = self.screen("old text\u{1b}[?2004h", cols: 20, rows: 5)
        var new = old.resized(cols: 30, rows: 8)
        new.feed(Array("\u{1b}[r\u{1b}[0m\u{1b}[H\u{1b}[2Jnew\r\ntext".utf8))
        let diff = HostScreenDiff.bytes(from: old, to: new)
        #expect(String(decoding: diff, as: UTF8.self).hasPrefix("\u{1b}[?25l\u{1b}[r\u{1b}[0m\u{1b}[H\u{1b}[2J"))
        var result = old.resized(cols: 30, rows: 8)
        result.feed(diff)
        #expect(result.canonical == new.canonical)
    }

    /// Scrolled output is scrolled in the emulator, so that what leaves at the top goes to
    /// its scrollback as it does with the server's own diffs.
    @Test func scrolledOutputScrollsTheEmulator() {
        var old = HostScreen(cols: 20, rows: 6)
        old.feed(Array((1...6).map { "line \($0)" }.joined(separator: "\r\n").utf8))
        var new = old
        new.feed(Array("\r\nline 7\r\nline 8\r\nline 9".utf8))
        let diff = String(decoding: HostScreenDiff.bytes(from: old, to: new), as: UTF8.self)
        #expect(diff.hasPrefix("\u{1b}[?25l\u{1b}[1;6r\u{1b}[6;1H\n\n\n\u{1b}[r"))
        #expect(diff.hasSuffix("\u{1b}[?25h"))
        #expect(!diff.contains("line 4"))
        #expect(diff.contains("line 9"))
        // A status row that stays: the rows above it scroll.
        var status = old
        status.feed(Array("\u{1b}[1;5r\u{1b}[5;1H\n\n\u{1b}[r\u{1b}[4;1Hnew a\r\nnew b".utf8))
        let partial = String(decoding: HostScreenDiff.bytes(from: old, to: status), as: UTF8.self)
        #expect(partial.hasPrefix("\u{1b}[?25l\u{1b}[1;5r\u{1b}[5;1H\n\n\u{1b}[r"))
        #expect(!partial.contains("line 6"))
        // A screen that only changed in place is not scrolled.
        var inPlace = old
        inPlace.feed(Array("\u{1b}[3;1Hchanged".utf8))
        #expect(!HostScreenDiff.bytes(from: old, to: inPlace).contains(0x0a))
    }

    @Test func bellClipboardAndTitleAreWrittenOnceForAChange() {
        let base = self.screen("x")
        var rung = base
        rung.feed(Array("\u{7}\u{1b}]52;c;YQ==\u{7}\u{1b}]2;t\u{7}y".utf8))
        var later = rung
        later.feed(Array("z".utf8))
        let first = String(decoding: HostScreenDiff.bytes(from: base, to: rung), as: UTF8.self)
        #expect(first.filter { $0 == "\u{7}" }.count == 3)  // the bell and two terminators
        #expect(first.contains("\u{1b}]52;c;YQ==\u{7}"))
        #expect(first.contains("\u{1b}]2;t\u{7}"))
        // From a state that had them already: nothing of the kind.
        let second = String(decoding: HostScreenDiff.bytes(from: rung, to: later), as: UTF8.self)
        #expect(!second.contains("\u{7}"))
        #expect(!second.contains("\u{1b}]"))
        // Three bells on the way are one bell, as in the server's diffs.
        var thrice = base
        thrice.feed([7, 7, 7])
        #expect(HostScreenDiff.bytes(from: base, to: thrice) == [7])
    }

    @Test func unusualCharactersAreAddressedOneByOne() {
        let old = HostScreen(cols: 20, rows: 2)
        var new = old
        new.feed(Array("ab🇩🇪cd".utf8))
        let diff = String(decoding: HostScreenDiff.bytes(from: old, to: new), as: UTF8.self)
        // After each half of the flag the next cell gets a position of its own.
        #expect(diff.contains("ab🇩\u{1b}[1;4H🇪\u{1b}[1;5Hcd"))
    }
}

/// What the screen model costs per frame (ADR 0019). Prints a table; run it in release:
/// `MOSHAMMER_SCREEN_BENCH=1 swift test -c release --filter screenModelCost`.
@Suite struct HostScreenCostTests {
    static func row(_ index: Int, cols: Int, frame: Int) -> String {
        var text = "\u{1b}[0;38;5;\(1 + (index + frame) % 200)m"
        var column = 0
        while column < cols - 12 {
            if column % 24 == 12 { text += "\u{1b}[0;1;38;2;\(index * 3 % 255);90;\(frame % 255);48;5;\(17 + column % 6)m" }
            let word = "w\(frame)x\(index * 7 + column) "
            text += word
            column += word.count
        }
        return text + "\u{1b}[0m\u{1b}[K"
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MOSHAMMER_SCREEN_BENCH"] != nil))
    func screenModelCost() {
        var lines = ["", "== Screen model cost per frame (median of 300 frames; apply = the server's diff onto our copy of its base, diff = our bytes for the terminal) =="]
        let clock = ContinuousClock()
        func median(_ values: [Duration]) -> Double {
            let sorted = values.sorted()
            let value = sorted[sorted.count / 2]
            return Double(value.components.attoseconds) / 1e12 + Double(value.components.seconds) * 1e6
        }
        for (cols, rows) in [(84, 40), (200, 60)] {
            for workload in ["scroll 5 rows", "repaint all rows", "one row", "one cell"] {
                // The server's side: a chain of states.
                var states: [HostScreen] = [HostScreen(cols: cols, rows: rows)]
                var first = states[0]
                first.feed(Array((0..<rows).map { Self.row($0, cols: cols, frame: 0) }.joined(separator: "\r\n").utf8))
                states.append(first)
                for frame in 1...302 {
                    var next = states[states.count - 1]
                    var text = ""
                    switch workload {
                    case "scroll 5 rows":
                        text = "\u{1b}[\(rows);1H" + (0..<5).map { "\r\n" + Self.row($0, cols: cols, frame: frame) }.joined()
                    case "repaint all rows":
                        text = "\u{1b}[H" + (0..<rows).map { Self.row($0, cols: cols, frame: frame) }.joined(separator: "\r\n")
                    case "one row":
                        text = "\u{1b}[\(1 + frame % rows);1H" + Self.row(frame, cols: cols, frame: frame)
                    default:
                        text = "\u{1b}[\(rows);\(1 + frame % (cols - 1))Hx"
                    }
                    next.feed(Array(text.utf8))
                    states.append(next)
                }
                // The client's side: every frame is built two states back, the terminal shows the one before.
                var applyTimes: [Duration] = []
                var diffTimes: [Duration] = []
                var serverBytes = 0
                var ourBytes = 0
                for index in 3..<303 {
                    let server = HostScreenDiff.bytes(from: states[index - 2], to: states[index])
                    serverBytes += server.count
                    var copy = states[index - 2]
                    applyTimes.append(clock.measure { _ = copy.apply(server) })
                    #expect(copy.canonical == states[index].canonical)
                    var ours: [UInt8] = []
                    diffTimes.append(clock.measure { ours = HostScreenDiff.bytes(from: states[index - 1], to: copy) })
                    ourBytes += ours.count
                }
                lines.append(
                    String(
                        format: "%3dx%-3d %@ apply %7.1f µs (%6d bytes)   diff %7.1f µs (%6d bytes)", cols, rows,
                        workload.padding(toLength: 17, withPad: " ", startingAt: 0), median(applyTimes), serverBytes / 300,
                        median(diffTimes), ourBytes / 300))
            }
            let cell = MemoryLayout<HostScreen.Cell>.stride
            lines.append(
                String(
                    format: "%3dx%-3d memory: %d bytes per cell, %d KiB per screen with no row shared, %d KiB for 16", cols, rows,
                    cell, cols * rows * cell / 1024, 16 * cols * rows * cell / 1024))
        }
        print(lines.joined(separator: "\n"))
    }
}
