import Foundation
import Testing
import Transport

@testable import MoshKit

/// Size changes against stock mosh-server 1.4.0 while the remote program keeps printing.
extension MoshInteropTests {
    /// Draws a numbered full screen, again after every `SIGWINCH` (counted in the last
    /// row), and updates a counter in row 3 about 30 times per second.
    static let resizeProgram = #"""
        draw() {
          read -r R C < <(stty size)
          printf '\033[2J\033[H'
          for ((i = 1; i < R; i++)); do printf 'row %02d of %dx%d\r\n' "$i" "$R" "$C"; done
          draws=$((draws + 1))
          printf 'last row %dx%d draws=%d' "$R" "$C" "$draws"
        }
        dirty=1
        draws=0
        trap 'dirty=1' WINCH
        n=0
        while :; do
          if [ "$dirty" = 1 ]; then dirty=0; draw; fi
          n=$((n + 1))
          printf '\033[3;30Htick%05d\033[1;1H' "$((n % 100000))"
          sleep 0.03
        done
        """#

    static func lastNumber(after marker: String, in text: String) -> Int? {
        guard let range = text.range(of: marker, options: .backwards) else { return nil }
        return Int(text[range.upperBound...].prefix { $0.isNumber })
    }

    static func resizeScreenIsRight(_ recorder: MoshRecorder, cols: Int, rows: Int) -> Bool {
        let lines = recorder.lines
        guard lines.count == rows, lines[rows - 1].hasPrefix("last row \(rows)x\(cols) draws=") else { return false }
        for index in 1..<rows where index != 3 {
            let number = index < 10 ? "0\(index)" : "\(index)"
            if lines[index - 1] != "row \(number) of \(rows)x\(cols)" { return false }
        }
        return lines[2].hasPrefix("row 03 of \(rows)x\(cols)")
    }

    /// A burst of size changes (a pinch, a keyboard animation, a rotation) must leave the
    /// session alive and in step: afterwards the server still sends, and one more size
    /// change brings a repaint that is exactly the remote program's screen.
    ///
    /// First the case behind rule S-14: a size and, at once, the old size again. Sent
    /// together, the stock server does nothing (no `SIGWINCH`, no repaint: observed with
    /// this test before the core held the second size back), which leaves a terminal that
    /// was resized twice on our side with a screen nobody repaints. Now each size gets
    /// its own repaint.
    @Test func rapidResizesKeepTheSessionInStep() async throws {
        let script = "$HOME/.moshkit-resize-\(UInt32.random(in: 0..<UInt32.max)).sh"
        let encoded = Data(Self.resizeProgram.utf8).base64EncodedString()
        #expect(try await MoshInterop.remote("printf %s '\(encoded)' | base64 -d > \"\(script)\"").exitStatus == 0)
        defer { Task { try? await MoshInterop.remote("rm -f \"\(script)\"") } }

        try await self.withSession(startup: .shell("bash \(script)")) { transport, recorder in
            #expect(await recorder.wait { Self.resizeScreenIsRight($0, cols: 80, rows: 24) })

            // There and back in one go.
            let drawsBefore = Self.lastNumber(after: "draws=", in: recorder.lines.last ?? "") ?? -1
            let bytesBefore = recorder.byteCount
            try await transport.resize(cols: 70, rows: 20)
            try await transport.resize(cols: 80, rows: 24)
            try await Task.sleep(for: .milliseconds(1500))
            let since = Array(Array(recorder.raw.utf8).dropFirst(bytesBefore))
            let drawsAfter = Self.lastNumber(after: "draws=", in: recorder.lines.last ?? "") ?? -1
            // A repaint clears the screen (rule S-9).
            let clear = Array("\u{1b}[2J".utf8)
            let repainted = since.count >= clear.count
                && (0...(since.count - clear.count)).contains { Array(since[$0..<($0 + clear.count)]) == clear }
            #expect(drawsAfter >= drawsBefore + 1, "the remote program never saw a size change")
            #expect(repainted, "no repaint from the server")
            // Whatever the server did, the screen it describes is the program's.
            #expect(Self.resizeScreenIsRight(recorder, cols: 80, rows: 24), "\(recorder.lines.prefix(4))")

            var generator = SeededGenerator(seed: 7)
            for round in 1...8 {
                // A storm: the screen model cannot follow sizes it is not told about, so
                // it is only checked after the final, separate size change.
                for _ in 0..<12 {
                    let cols = Int.random(in: 60...120, using: &generator)
                    let rows = Int.random(in: 16...40, using: &generator)
                    try await transport.resize(cols: cols, rows: rows)
                    try await Task.sleep(for: .milliseconds(Int.random(in: 0...12, using: &generator)))
                }
                try await transport.resize(cols: 90 + round, rows: 30)
                try await Task.sleep(for: .milliseconds(700))
                // Alive: the counter keeps changing the screen.
                let count = recorder.byteCount
                #expect(
                    await recorder.wait(timeout: .seconds(3)) { $0.byteCount > count },
                    "round \(round): no output after the storm")
                // In step: a size change repaints, and the repaint is the program's screen.
                let (cols, rows) = (80 + round, 24 + round % 3)
                recorder.resizeScreen(cols: cols, rows: rows)
                try await transport.resize(cols: cols, rows: rows)
                #expect(
                    await recorder.wait(timeout: .seconds(5)) { Self.resizeScreenIsRight($0, cols: cols, rows: rows) },
                    "round \(round): \(recorder.lines.prefix(4))")
            }
            #expect(transport.currentState == .connected)
        }
    }
}
