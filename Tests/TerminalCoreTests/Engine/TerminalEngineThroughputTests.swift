import TerminalCore
import Testing

@Suite struct TerminalEngineThroughputTests {
    /// About 20 MB of what a busy agent session looks like: coloured build
    /// output, a redrawn status line, CJK and emoji, cursor addressing.
    private static func mixedAnsiOutput(megabytes: Int) -> [UInt8] {
        var block = ""
        for index in 0..<400 {
            block += "\(esc)[32m[\(index)]\(esc)[0m Compiling \(esc)[1mModule\(index % 17)\(esc)[0m "
            block += "Sources/Module\(index % 17)/File\(index).swift:\(index):\(index % 80)\r\n"
            block += "\(esc)[38;2;\(index % 256);120;200mwarning:\(esc)[0m variable 'x\(index)' was never used\r\n"
            if index % 5 == 0 {
                block += "\(esc)[?2026h\(esc)[s\(esc)[1;1H\(esc)[44;97m status \(index)/400 \(esc)[K\(esc)[0m\(esc)[u\(esc)[?2026l"
            }
            if index % 7 == 0 {
                block += "\u{65E5}\u{672C}\u{8A9E}\u{306E}\u{30C6}\u{30AD}\u{30B9}\u{30C8} \u{1F680}\u{2728} "
                block += "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} done\r\n"
            }
            if index % 11 == 0 {
                block += "\(esc)[3;4;35mitalic underlined\(esc)[0m\t\(esc)[7minverse\(esc)[27m "
                block += String(repeating: "=", count: 120) + "\r\n"
            }
        }
        let unit = Array(block.utf8)
        var data: [UInt8] = []
        data.reserveCapacity(megabytes * 1_000_000 + unit.count)
        while data.count < megabytes * 1_000_000 { data += unit }
        return data
    }

    @Test func feedThroughput() throws {
        let data = Self.mixedAnsiOutput(megabytes: 20)
        let engine = try GhosttyTerminalEngine(cols: 120, rows: 40, scrollbackLimit: 10_000)
        let state = try engine.makeRenderState()

        // Feed in network-sized pieces, as a transport would deliver them.
        let pieceSize = 32 * 1024
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let end = min(offset + pieceSize, bytes.count)
                    engine.feed(UnsafeRawBufferPointer(rebasing: bytes[offset..<end]))
                    offset = end
                }
            }
        }
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let megabytes = Double(data.count) / 1_000_000
        let rate = megabytes / seconds

        // One full frame after the burst, for a sense of render-state cost.
        var cells = 0
        let frame = clock.measure {
            state.update()
            state.forEachRow(dirtyOnly: false) { cells += $0.cells.count }
            state.markClean()
        }
        let frameMicros = Double(frame.components.attoseconds) / 1e12 + Double(frame.components.seconds) * 1e6

        print(
            "TerminalEngine throughput: \(String(format2: megabytes)) MB in \(String(format2: seconds)) s"
                + " = \(String(format2: rate)) MB/s; full frame of \(cells) cells read in"
                + " \(String(format2: frameMicros)) us")

        #expect(cells == 120 * 40)
        #expect(engine.scrollbar.totalRows > 40)
        // Generous: a debug build on a loaded CI machine must still pass.
        #expect(rate > 2, "feed throughput \(rate) MB/s")
    }
}

extension String {
    /// Two decimals without Foundation.
    fileprivate init(format2 value: Double) {
        let scaled = Int((value * 100).rounded())
        let fraction = scaled % 100
        self = "\(scaled / 100).\(fraction < 10 ? "0" : "")\(fraction)"
    }
}
