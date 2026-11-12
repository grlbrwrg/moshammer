import Foundation
import TerminalCore
import Testing

@testable import MoshKit

/// MoshKit's own copies of host screens (`HostScreen`, ADR 0019) against the terminal
/// engine of the app. MoshKit must not know the engine, so this lives here.
///
/// Two things have to hold for a Mosh session to show the right screen:
/// 1. `HostScreen.apply` reads the server's diffs as the engine does (same cells, cursor,
///    wraps), so that our copy of a state is what the engine would show in it.
/// 2. The bytes of `HostScreenDiff` take the engine from one state to another exactly as
///    the server's own bytes would have.
///
/// Both are checked the same way: one engine gets the whole output, the other gets our
/// diffs between copies of states, and their screens are compared cell by cell.
@Suite struct MoshScreenEngineTests {
    struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            self.state &+= 0x9e37_79b9_7f4a_7c15
            var z = self.state
            z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
            z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
            return z ^ (z >> 31)
        }
    }

    /// Characters as a remote program prints them. No flags: the engine gives a regional
    /// indicator two cells, the server one (`docs/mosh.md`, "Cell widths"); see
    /// `textAfterAFlagLandsWhereTheServerCountsIt`.
    static let samples: [String] = [
        "a", "b", "Z", "0", " ", "~", "é", "ß", "─", "│", "█", "→", "漢", "字", "한", "😀", "e\u{301}", "\u{e0b0}", "✓", "…",
    ]

    static func style(_ generator: inout Generator) -> String {
        var codes = ["0"]
        for code in [1, 2, 3, 4, 5, 7, 8, 9] where Int.random(in: 0..<6, using: &generator) == 0 { codes.append(String(code)) }
        switch Int.random(in: 0..<4, using: &generator) {
        case 0: codes.append("38;5;\(Int.random(in: 0...255, using: &generator))")
        case 1: codes.append("38;2;\(Int.random(in: 0...255, using: &generator));7;200")
        default: break
        }
        switch Int.random(in: 0..<4, using: &generator) {
        case 0: codes.append("48;5;\(Int.random(in: 0...255, using: &generator))")
        case 1: codes.append("48;2;1;\(Int.random(in: 0...255, using: &generator));3")
        default: break
        }
        return "\u{1b}[" + codes.joined(separator: ";") + "m"
    }

    /// One step of output in the repertoire of a Mosh diff (rule D-1).
    static func step(cols: Int, rows: Int, _ generator: inout Generator) -> String {
        func position() -> String {
            "\u{1b}[\(Int.random(in: 1...rows, using: &generator));\(Int.random(in: 1...cols, using: &generator))H"
        }
        switch Int.random(in: 0..<24, using: &generator) {
        case 0...7:
            var text = ""
            for _ in 0..<Int.random(in: 1...30, using: &generator) {
                text += self.samples[Int.random(in: 0..<self.samples.count, using: &generator)]
            }
            return text
        case 8, 9: return position()
        case 10: return "\r\n"
        case 11: return String(repeating: "\n", count: Int.random(in: 1...3, using: &generator))
        case 12: return "\u{1b}[K"
        case 13: return "\u{1b}[\(Int.random(in: 1...12, using: &generator))X"
        case 14, 15: return self.style(&generator)
        case 16:
            let bottom = Int.random(in: 2...rows, using: &generator)
            return "\u{1b}[0m\u{1b}[1;\(bottom)r\u{1b}[\(bottom);1H"
                + String(repeating: "\n", count: Int.random(in: 1...min(bottom, 5), using: &generator)) + "\u{1b}[r" + position()
        case 17: return "\u{1b}[\(rows);1H" + String(repeating: "\r\n", count: Int.random(in: 1...rows, using: &generator))
        case 18: return Int.random(in: 0..<8, using: &generator) == 0 ? "\u{1b}[0m\u{1b}[H\u{1b}[2J" : "\u{1b}[H"
        case 19:
            let mode = [25, 2004, 1004, 1000, 1002, 1003, 1005, 1006, 1015][Int.random(in: 0..<9, using: &generator)]
            return "\u{1b}[?\(mode)\(Bool.random(using: &generator) ? "h" : "l")"
        case 20: return "\u{1b}]\([0, 2][Int.random(in: 0..<2, using: &generator)]);title \(Int.random(in: 0..<4, using: &generator))\u{7}"
        case 21:
            let row = Int.random(in: 1...rows, using: &generator)
            return "\u{1b}[\(row);\(cols)H" + ["x", "y", "漢", "ab", "😀z"][Int.random(in: 0..<5, using: &generator)]
        case 22: return "\u{1b}[\(Int.random(in: 1...rows, using: &generator));\(max(1, cols - 1))H" + "字x"
        default: return "\u{8}"
        }
    }

    static func apply(_ text: String, to screen: inout HostScreen, sourceLocation: SourceLocation = #_sourceLocation) {
        let understood = screen.apply(Array(text.utf8))
        #expect(understood, "the screen model refused the bytes", sourceLocation: sourceLocation)
    }

    /// Everything of an engine's screen that a user can see or that input depends on.
    struct Seen: Equatable {
        var rows: [TerminalRenderRow]
        var cursor: TerminalCursor
        var modes: TerminalModes
        var title: String
    }

    /// An engine as a Mosh leg sets it up: grapheme clustering off (ADR 0011).
    static func engine(cols: Int, rows: Int) throws -> GhosttyTerminalEngine {
        let engine = try GhosttyTerminalEngine(cols: cols, rows: rows)
        engine.feed("\u{1b}[?2027l")
        return engine
    }

    static func seen(_ engine: GhosttyTerminalEngine) throws -> Seen {
        let state = try engine.makeRenderState()
        state.update(honoringRenderHold: false)
        var rows = state.rows()
        for index in rows.indices {
            rows[index].isDirty = false
            // A cell without a character shows its background and nothing else. The
            // engine keeps the whole rendition in the cell a wide character left empty at
            // the end of a row; our copy keeps the background, as for any erased cell.
            for column in rows[index].cells.indices where rows[index].cells[column].text.isEmpty && rows[index].cells[column].width != .spacerTail {
                rows[index].cells[column].width = .narrow
                rows[index].cells[column].foreground = nil
                rows[index].cells[column].underlineColor = nil
                rows[index].cells[column].underline = .none
                rows[index].cells[column].attributes = []
            }
            // That cell is also where the engine's bookkeeping goes further than ours
            // (when the wide character is replaced later, the cell changes its kind, and
            // erasing then treats it differently): its background is not compared.
            if let last = rows[index].cells.indices.last, rows[index].cells[last].text.isEmpty {
                rows[index].cells[last].background = nil
            }
        }
        return Seen(rows: rows, cursor: state.cursor, modes: engine.modes, title: engine.title)
    }

    static func describe(_ a: Seen, _ b: Seen) -> String {
        var lines: [String] = []
        for (index, pair) in zip(a.rows, b.rows).enumerated() where pair.0 != pair.1 {
            var detail = ""
            if let column = zip(pair.0.cells, pair.1.cells).enumerated().first(where: { $0.element.0 != $0.element.1 })?.offset {
                func short(_ cell: TerminalCell) -> String {
                    "\(cell.text.unicodeScalars.map { String($0.value, radix: 16) }) \(cell.width) fg \(String(describing: cell.foreground)) bg \(String(describing: cell.background)) attrs \(cell.attributes.rawValue) ul \(cell.underline)"
                }
                detail = " column \(column): \(short(pair.0.cells[column])) | \(short(pair.1.cells[column]))"
            }
            lines.append("row \(index): \(pair.0.text.debugDescription) wraps \(pair.0.wrapsToNextRow) | \(pair.1.text.debugDescription) wraps \(pair.1.wrapsToNextRow)\(detail)")
        }
        if a.cursor != b.cursor { lines.append("cursor \(a.cursor) | \(b.cursor)") }
        if a.modes != b.modes { lines.append("modes differ") }
        if a.title != b.title { lines.append("title \(a.title) | \(b.title)") }
        return lines.prefix(6).joined(separator: "\n")
    }

    /// Step by step: after every piece of output our copy has the engine's text, cursor
    /// and soft-wrap marks.
    /// Long and CPU-bound. It gives way regularly and its cases run one after the other,
    /// so that tests with deadlines running beside it are not starved (they timed out in CI).
    @Test(.serialized, arguments: [21, 22, 23, 24, 25, 26, 27, 28] as [UInt64])
    func ourCopyReadsOutputAsTheEngineDoes(seed: UInt64) async throws {
        var generator = Generator(state: seed)
        for round in 0..<20 {
            let cols = [4, 9, 20, 84][Int.random(in: 0..<4, using: &generator)]
            let rows = [3, 6, 24, 40][Int.random(in: 0..<4, using: &generator)]
            let engine = try Self.engine(cols: cols, rows: rows)
            var model = HostScreen(cols: cols, rows: rows)
            var history: [String] = []
            for step in 0..<120 {
                await Task.yield()
                let output = Self.step(cols: cols, rows: rows, &generator)
                history.append(output.debugDescription)
                engine.feed(output)
                Self.apply(output, to: &model)
                let seen = try Self.seen(engine)
                let text = seen.rows.map { row -> String in
                    var text = row.text
                    while text.hasSuffix(" ") { text.removeLast() }
                    return text
                }
                // Without the last column: see `seen`.
                let ourBackgrounds = model.lines.map { row in row.cells.dropLast().map { $0.style.background != 0 ? "B" : "." }.joined() }
                let engineBackgrounds = seen.rows.map { row in row.cells.dropLast().map { $0.background != nil ? "B" : "." }.joined() }
                let ourWraps = model.lines.map(\.wrapped)
                let engineWraps = seen.rows.map(\.wrapsToNextRow)
                let same =
                    model.text == text && ourWraps == engineWraps && ourBackgrounds == engineBackgrounds
                    && seen.cursor.position == TerminalPosition(column: model.cursorX, row: model.cursorY)
                    && seen.cursor.isVisible == model.mode(25)
                if !same {
                    var report = "seed \(seed) round \(round) step \(step), \(cols)x\(rows), cursor \(model.cursorX),\(model.cursorY)"
                    report += " engine \(String(describing: seen.cursor.position))\nlast steps: \(history.suffix(14))"
                    for row in 0..<rows where model.text[row] != text[row] || ourWraps[row] != engineWraps[row] || ourBackgrounds[row] != engineBackgrounds[row] {
                        report += "\nrow \(row): ours \(model.text[row].debugDescription) \(ourWraps[row] ? "wraps" : "") \(ourBackgrounds[row])"
                        report += "\n        engine \(text[row].debugDescription) \(engineWraps[row] ? "wraps" : "") \(engineBackgrounds[row])"
                        report += "\n        kinds ours \(model.lines[row].cells.map { $0.kind }) engine \(seen.rows[row].cells.map { "\($0.width)".prefix(2) })"
                        if row > 0 { report += " above: ours \(model.text[row - 1].debugDescription) \(ourWraps[row - 1])" }
                    }
                    Issue.record(Comment(rawValue: report))
                }
                if !same { return }
            }
        }
    }

    /// A session's worth of states. The reference engine gets every byte the remote side
    /// produced. The other one is driven like the receiver drives the app's engine: now
    /// the server's own bytes (the diff was built on what it shows), now our diff from the
    /// copy of what it shows to the copy of the new state (the diff was built on an
    /// earlier state).
    @Test(arguments: [1, 2, 3, 4, 5, 6, 7, 8, 9, 10] as [UInt64])
    func ourDiffsGiveTheEngineTheScreenTheServersBytesGive(seed: UInt64) throws {
        var generator = Generator(state: seed)
        for round in 0..<12 {
            let cols = [4, 9, 20, 84][Int.random(in: 0..<4, using: &generator)]
            let rows = [3, 6, 24, 40][Int.random(in: 0..<4, using: &generator)]
            let reference = try Self.engine(cols: cols, rows: rows)
            let driven = try Self.engine(cols: cols, rows: rows)
            var model = HostScreen(cols: cols, rows: rows)
            var shown = model
            for state in 0..<25 {
                var output = ""
                for _ in 0..<Int.random(in: 1...8, using: &generator) { output += Self.step(cols: cols, rows: rows, &generator) }
                reference.feed(output)
                let before = model
                let understood = model.apply(Array(output.utf8))
                #expect(understood)
                if shown == before, Bool.random(using: &generator) {
                    driven.feed(output)
                } else if Int.random(in: 0..<3, using: &generator) > 0 {
                    driven.feed(HostScreenDiff.bytes(from: shown, to: model))
                } else {
                    // A frame the receiver could not use: the engine stays where it is.
                    continue
                }
                shown = model
                let expected = try Self.seen(reference)
                let actual = try Self.seen(driven)
                #expect(
                    expected == actual,
                    Comment(rawValue: "seed \(seed) round \(round) state \(state), \(cols)x\(rows):\n\(Self.describe(expected, actual))"))
                if expected != actual { return }
            }
        }
    }

    /// Our copy of a state alone is enough to paint it: a repaint into an empty engine
    /// (what a new size gets) shows what the engine that saw everything shows.
    @Test(arguments: [11, 12, 13, 14, 15, 16] as [UInt64])
    func aRepaintFromOurCopyShowsTheScreenTheEngineWouldHave(seed: UInt64) throws {
        var generator = Generator(state: seed)
        for round in 0..<20 {
            let cols = [4, 9, 20, 84][Int.random(in: 0..<4, using: &generator)]
            let rows = [3, 6, 24, 40][Int.random(in: 0..<4, using: &generator)]
            let reference = try Self.engine(cols: cols, rows: rows)
            var model = HostScreen(cols: cols, rows: rows)
            for _ in 0..<Int.random(in: 1...80, using: &generator) {
                let output = Self.step(cols: cols, rows: rows, &generator)
                reference.feed(output)
                let understood = model.apply(Array(output.utf8))
                #expect(understood)
            }
            let painted = try Self.engine(cols: cols, rows: rows)
            painted.feed("leftovers of another size\r\n\u{1b}[0;7mthat a repaint has to remove")
            painted.feed(HostScreenDiff.bytes(from: HostScreen(cols: cols, rows: rows), to: model, repaint: true))
            let expected = try Self.seen(reference)
            let actual = try Self.seen(painted)
            #expect(
                expected == actual, "seed \(seed) round \(round), \(cols)x\(rows):\n\(Self.describe(expected, actual))")
            if expected != actual { return }
            // And the copy reads the screen as the engine does.
            #expect(model.text == expected.rows.map { row in
                var text = row.text
                while text.hasSuffix(" ") { text.removeLast() }
                return text
            })
            #expect(expected.cursor.position == TerminalPosition(column: model.cursorX, row: model.cursorY))
        }
    }

    /// Why bytes alone are not enough (ADR 0019, option b): the diffs A→M and A→N of
    /// scrolling output, as the server writes them. Feeding A→N to an engine that is
    /// already in M scrolls a second time; the diff M→N cannot be cut out of A→N either,
    /// because A→N does not begin with A→M. Our copy of A plus the differ gets it right.
    @Test func aDiffForAnEarlierStateCannotBeFedToTheEngineAsItIs() throws {
        let cols = 20
        let rows = 5
        var a = HostScreen(cols: cols, rows: rows)
        Self.apply("one\r\ntwo\r\nthree\r\nfour\r\nfive", to: &a)
        var m = a
        Self.apply("\r\nsix", to: &m)
        var n = m
        Self.apply("\r\nseven", to: &n)
        // What the server sends for A→M and A→N: scroll by one and by two rows (rule D-3).
        let toM = "\u{1b}[0m\u{1b}[1;5r\u{1b}[5;1H\n\u{1b}[r\u{1b}[5;1Hsix"
        let toN = "\u{1b}[0m\u{1b}[1;5r\u{1b}[5;1H\n\n\u{1b}[r\u{1b}[4;1Hsix\r\nseven"
        var check = a
        Self.apply(toM, to: &check)
        #expect(check.text == m.text)
        check = a
        Self.apply(toN, to: &check)
        #expect(check.text == n.text)
        #expect(!toN.hasPrefix(toM))

        let wrong = try Self.engine(cols: cols, rows: rows)
        wrong.feed("one\r\ntwo\r\nthree\r\nfour\r\nfive")
        wrong.feed(toM)
        wrong.feed(toN)
        #expect(wrong.text(inViewportRows: 0..<rows).map(\.text) == ["four", "five", "six", "six", "seven"])

        let right = try Self.engine(cols: cols, rows: rows)
        right.feed("one\r\ntwo\r\nthree\r\nfour\r\nfive")
        right.feed(toM)
        right.feed(HostScreenDiff.bytes(from: m, to: n))
        #expect(right.text(inViewportRows: 0..<rows).map(\.text) == ["three", "four", "five", "six", "seven"])
    }

    /// The known difference in cell widths (a flag is two cells for the server, four for
    /// the engine): text after a flag is addressed again in our diffs, so it stands where
    /// the server counts it, not two cells to the right as when the engine is left to count.
    @Test func textAfterAFlagLandsWhereTheServerCountsIt() throws {
        let old = HostScreen(cols: 30, rows: 3)
        var new = old
        let understood = new.apply(Array("ab🇩🇪cd".utf8))
        #expect(understood)
        #expect(new.cursorX == 6)
        let engine = try Self.engine(cols: 30, rows: 3)
        engine.feed(HostScreenDiff.bytes(from: old, to: new))
        let row = engine.text(inViewportRows: 0..<1)[0]
        let column = row.columns[row.text.distance(from: row.text.startIndex, to: row.text.firstIndex(of: "c")!)]
        #expect(column == 4)
        #expect(engine.cursorPosition == TerminalPosition(column: 6, row: 0))
    }

    /// Scrolled output still goes to the engine's scrollback when it arrives through our
    /// diffs, as it does through the server's.
    @Test func scrollingThroughOurDiffsFillsTheScrollback() throws {
        let direct = try Self.engine(cols: 30, rows: 6)
        let driven = try Self.engine(cols: 30, rows: 6)
        var model = HostScreen(cols: 30, rows: 6)
        var shown = model
        for line in 1...40 {
            let output = (line == 1 ? "" : "\r\n") + "line \(line)"
            direct.feed(output)
            let understood = model.apply(Array(output.utf8))
            #expect(understood)
            // Every third state reaches the engine, as a diff from the one it shows.
            if line % 3 == 0 || line == 40 {
                driven.feed(HostScreenDiff.bytes(from: shown, to: model))
                shown = model
            }
        }
        #expect(try Self.seen(direct) == Self.seen(driven))
        #expect(direct.scrollbar.totalRows == 40)
        #expect(driven.scrollbar.totalRows == direct.scrollbar.totalRows)
        driven.scrollViewportToTop()
        #expect(driven.text(inViewportRows: 0..<3).map(\.text) == ["line 1", "line 2", "line 3"])
    }
}
