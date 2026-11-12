import Foundation
import Testing
import Transport

@testable import MoshKit

/// The screen model (ADR 0019) against stock mosh-server 1.4.0: everything the server
/// writes into diffs is modelled (rule D-1), our copy of the newest state is the screen a
/// terminal makes of the output, events arrive once, and characters take the cells the
/// server counts (rule D-5).
extension MoshInteropTests {
    /// A session through a relay that delays every datagram, so that the server's frames
    /// are built on states the terminal has left.
    func withDelayedSession(
        milliseconds: Int64 = 30, cols: Int = 80, rows: Int = 24, options: MoshOptions = MoshOptions(),
        _ body: (MoshTransport, MoshRecorder) async throws -> Void
    ) async throws {
        await MoshInterop.killAllServers()
        let (endpoint, _) = try await MoshInterop.startServer()
        let relay = try await LossyRelay(
            serverHost: endpoint.host, serverPort: endpoint.port, settings: .init(loss: 0, delay: .milliseconds(milliseconds)))
        let transport = MoshTransport(
            endpoint: MoshEndpoint(host: "127.0.0.1", port: relay.port, key: endpoint.key), cols: cols, rows: rows,
            options: options)
        let recorder = MoshRecorder(transport, cols: cols, rows: rows)
        do {
            try await transport.connect()
            try await body(transport, recorder)
        } catch {
            await transport.close()
            await relay.close()
            await MoshInterop.killAllServers()
            throw error
        }
        await transport.close()
        await relay.close()
        await MoshInterop.killAllServers()
    }

    /// Waits until our copy of the screen and the screen made of the output agree and
    /// hold `marker`, then checks that nothing was outside the model so far.
    func expectModelMatchesScreen(
        _ transport: MoshTransport, _ recorder: MoshRecorder, marker: String, _ step: String
    ) async throws {
        var ours: [String] = []
        var shown: [String] = []
        let deadline = ContinuousClock.now + .seconds(12)
        while ContinuousClock.now < deadline {
            ours = await transport.screenStatusForTesting()?.screen?.text ?? ["<no model>"]
            shown = recorder.lines
            if ours == shown, shown.contains(where: { $0.contains(marker) }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(ours == shown, "\(step): our copy of the screen differs from the terminal's")
        #expect(shown.contains { $0.contains(marker) }, "\(step): the output never arrived: \(shown.filter { !$0.isEmpty }.suffix(4))")
        let statistics = await transport.statisticsForTesting()
        #expect(statistics?.hostDiffsNotModelled == 0, "\(step): a diff outside the screen model")
        #expect(statistics?.hostDiffsRepainted == 0, "\(step): the differ failed its own check")
        #expect(recorder.screen.unhandled.isEmpty, "\(step): \(recorder.screen.unhandled)")
    }

    @Test func theServersDiffsAreModelledAndOurCopyIsTheScreen() async throws {
        try await self.withDelayedSession { transport, recorder in
            #expect(await recorder.waitForPrompt())
            let steps: [(name: String, command: String)] = [
                (
                    "renditions",
                    "printf '\\033[1;31mred\\033[0m \\033[38;5;200mc256\\033[48;5;20mbg\\033[0m \\033[38;2;1;2;3mrgb\\033[48;2;9;8;7mbgrgb\\033[0m \\033[4mund\\033[0m \\033[7mrev\\033[0m \\033[3mita\\033[0m \\033[5mbli\\033[0m \\033[2mdim\\033[0m \\033[9mstr\\033[0m \\033[8minv\\033[0m \\033[91;102mbright\\033[0m\\n'"
                ),
                (
                    "modes on",
                    "printf '\\033[?1h\\033=\\033[?2004h\\033[?1000h\\033[?1002h\\033[?1003h\\033[?1006h\\033[?1004h\\033[?1015h\\033[?1005h'; sleep 0.4"
                ),
                (
                    "modes off",
                    "printf '\\033[?1l\\033>\\033[?1000l\\033[?1002l\\033[?1003l\\033[?1006l\\033[?1004l\\033[?1015l\\033[?1005l'; sleep 0.4"
                ),
                ("cursor and reverse video", "printf '\\033[?25l\\033[?5h'; sleep 0.4; printf '\\033[?25h\\033[?5l'"),
                (
                    "insert mode, origin, no wrap, cursor style",
                    "printf '\\033[4h\\033[?6h\\033[?7l\\033[4 q\\033[?12h'; sleep 0.4; printf '\\033[4l\\033[?6l\\033[?7h\\033[0 q\\033[?12l'"
                ),
                (
                    "scroll region",
                    "clear; printf '\\033[5;10r\\033[10;1H'; for i in 1 2 3 4 5 6 7 8; do echo line$i; sleep 0.05; done; printf '\\033[r\\033[20;1H'"
                ),
                ("reverse index", "clear; printf 'top\\n\\033[H\\033M\\033M\\033Mafter-ri'; sleep 0.3; printf '\\033[20;1H'"),
                (
                    "insert and delete lines",
                    "clear; for i in 1 2 3 4 5 6; do echo row$i; done; sleep 0.2; printf '\\033[2;1H\\033[2L'; sleep 0.2; printf '\\033[1;1H\\033[1M'; sleep 0.2; printf '\\033[20;1H'"
                ),
                ("last column", "clear; printf '%079dX' 0; sleep 0.2; printf 'Y'; sleep 0.2; echo"),
                ("long line", "clear; printf '%0200d\\n' 7"),
                ("tabs and erasing", "clear; printf 'a\\tb\\tc\\n'; printf 'abcdefghij\\033[5D\\033[K\\n'; printf 'xyz\\033[1K\\n'"),
                ("alternate screen", "printf '\\033[?1049h\\033[Halt screen'; sleep 0.4; printf '\\033[?1049l'"),
                ("scrolling output", "clear; seq 1 3000"),
                ("a second of output without pause", "timeout 1 seq 1 999999999"),
                (
                    "a full-screen animation",
                    "clear; perl -e '$|=1; for $i (1..60) { print \"\\e[H\"; for $r (1..20) { print \"frame $i row $r \", \"x\" x (($i+$r)%40), \"\\e[K\\r\\n\" } select(undef,undef,undef,0.01) }'"
                ),
                ("pager", "seq 1 500 | less"),
            ]
            for (index, step) in steps.enumerated() {
                // Computed by the shell: the echo of the command line does not hold it.
                let marker = "step-\(index + 100)-ok"
                let echo = "echo step-$((\(index)+100))-ok"
                if step.name == "pager" {
                    try await self.type(step.command + "\r", into: transport)
                    for key in [" ", " ", "b", "j", "j", "k", "G", "g", "q"] {
                        try await Task.sleep(for: .milliseconds(150))
                        try await self.type(key, into: transport)
                    }
                    try await self.type(echo + "\r", into: transport)
                } else {
                    try await self.type(step.command + "; " + echo + "\r", into: transport)
                }
                try await self.expectModelMatchesScreen(transport, recorder, marker: marker, step.name)
            }
            // A full-screen program that redraws in place, with the round trip above the
            // frame interval throughout.
            try await self.type("top -d 0.2\r", into: transport)
            try await Task.sleep(for: .milliseconds(2500))
            try await self.type("q", into: transport)
            try await Task.sleep(for: .milliseconds(500))
            try await self.type("clear; echo final-$((6*7))-ok\r", into: transport)
            try await self.expectModelMatchesScreen(transport, recorder, marker: "final-42-ok", "top")

            let statistics = try #require(await transport.statisticsForTesting())
            // Frames built on a state the terminal had left were used, not dropped.
            #expect(statistics.hostDiffsRebased > 20, "\(statistics)")
            #expect(statistics.maxHeldScreens <= 16)
            #expect(statistics.maxHeldScreens >= 2)
        }
    }

    /// Rule S-19: the model starts as the server does, an empty screen of 80 × 24; a
    /// client of another size gets a repaint with its size first.
    @Test(arguments: [[80, 24], [84, 40], [200, 60], [40, 12]])
    func ourCopyOfTheScreenStartsRightAtAnySize(size: [Int]) async throws {
        try await self.withSession(cols: size[0], rows: size[1]) { transport, recorder in
            #expect(await recorder.waitForPrompt())
            try await self.type("echo size-$((6*7))-ok; stty size\r", into: transport)
            try await self.expectModelMatchesScreen(transport, recorder, marker: "size-42-ok", "\(size[0])x\(size[1])")
            let status = try #require(await transport.screenStatusForTesting())
            #expect(status.screen?.cols == size[0])
            #expect(status.screen?.rows == size[1])
            #expect(recorder.lines.contains("\(size[1]) \(size[0])"))
        }
    }

    /// Zellij: a multiplexer's whole repertoire arrives as the server's (rule D-1).
    @Test func aZellijSessionIsModelled() async throws {
        let name = "screen-model-\(UInt32.random(in: 0..<1_000_000))"
        try await self.withDelayedSession(cols: 84, rows: 40) { transport, recorder in
            #expect(await recorder.waitForPrompt())
            try await self.type("zellij attach -c \(name)\r", into: transport)
            #expect(await recorder.wait(timeout: .seconds(15)) { $0.lines.contains { $0.contains("Zellij") } })
            try await Task.sleep(for: .milliseconds(1500))
            // A new Zellij greets with a floating pane of tips: Escape dismisses it.
            try await self.type("\u{1b}", into: transport)
            try await Task.sleep(for: .milliseconds(700))
            try await self.type("for i in $(seq 1 40); do echo zellij-line-$i; sleep 0.02; done; echo pane-$((6*7))-ok\r", into: transport)
            try await self.expectModelMatchesScreen(transport, recorder, marker: "pane-42-ok", "output in a pane")
            try await self.type("timeout 1 seq 1 999999999; echo flood-$((6*7))-ok\r", into: transport)
            try await self.expectModelMatchesScreen(transport, recorder, marker: "flood-42-ok", "a second of output in a pane")
            let statistics = try #require(await transport.statisticsForTesting())
            #expect(statistics.hostDiffsNotModelled == 0)
            #expect(statistics.hostDiffsRebased > 0)
            // Ctrl-q leaves Zellij.
            try await self.type("\u{11}", into: transport)
            try await Task.sleep(for: .milliseconds(800))
        }
        _ = try? await MoshInterop.remote("zellij kill-session \(name) 2>/dev/null; zellij delete-session \(name) 2>/dev/null; true")
    }

    /// Bell, clipboard and title are in every diff the server builds on a state before
    /// them. The terminal must get each once.
    @Test func bellClipboardAndTitleArriveOnceOverASlowLink() async throws {
        try await self.withDelayedSession(milliseconds: 40) { transport, recorder in
            #expect(await recorder.waitForPrompt())
            let before = recorder.byteCount
            // Output goes on after each event, so that several frames are built on the
            // state before it.
            try await self.type(
                "out() { for i in $(seq 1 25); do echo line$i; sleep 0.02; done; }; out; printf '\\a'; out; printf '\\033]52;c;bW9zaGFtbWVy\\007'; out; printf '\\033]2;cadence title\\007'; out; echo events-$((6*7))-ok\r",
                into: transport)
            #expect(await recorder.waitForScreen("events-42-ok", timeout: .seconds(20)))
            try await Task.sleep(for: .milliseconds(500))
            let bytes = Array(recorder.raw.utf8.dropFirst(before))
            let text = String(decoding: bytes, as: UTF8.self)
            #expect(text.components(separatedBy: "\u{1b}]52;c;bW9zaGFtbWVy").count - 1 == 1, "clipboard requests")
            #expect(text.components(separatedBy: "\u{1b}]2;cadence title").count - 1 == 1, "title changes")
            // Bells: every BEL that does not end an OSC.
            var bells = 0
            var inCommand = false
            var index = 0
            while index < bytes.count {
                if bytes[index] == 0x1b, index + 1 < bytes.count, bytes[index + 1] == 0x5d {
                    inCommand = true
                } else if bytes[index] == 0x07 {
                    if inCommand { inCommand = false } else { bells += 1 }
                }
                index += 1
            }
            #expect(bells == 1, "the bell rang \(bells) times")
            let statistics = try #require(await transport.statisticsForTesting())
            #expect(statistics.hostDiffsRebased > 0)
            #expect(statistics.hostDiffsNotModelled == 0)
        }
    }

    /// Rule D-5: the server tells where its cursor is after `a` and one character (it
    /// answers a cursor position report itself); that is the width it counts.
    @Test func charactersTakeTheCellsTheServerCounts() async throws {
        let samples: [UInt32] = [
            0x41, 0xe9, 0xad, 0x300, 0x301, 0x36f, 0x483, 0x488, 0x600, 0x605, 0x610, 0x61c, 0x6dd, 0x70f, 0x890, 0x8e2, 0x93f,
            0xe31, 0xe33, 0x1100, 0x115f, 0x1160, 0x11ff, 0x1200, 0x200b, 0x200d, 0x200e, 0x2060, 0x20dd, 0x2190, 0x231a, 0x2500,
            0x2588, 0x25a0, 0x2600, 0x2614, 0x26a0, 0x2713, 0x2764, 0x2e80, 0x3000, 0x3001, 0x3041, 0x3099, 0x3248, 0x324f, 0x3250,
            0x4e00, 0x6f22, 0xa960, 0xac00, 0xd7a3, 0xd7b0, 0xe0b0, 0xf900, 0xfe00, 0xfe0f, 0xfe30, 0xfeff, 0xff01, 0xff61, 0xffe0,
            0xfff9, 0x110bd, 0x13430, 0x16fe4, 0x1b000, 0x1f004, 0x1f1e6, 0x1f1e9, 0x1f300, 0x1f3fb, 0x1f3fd, 0x1f600, 0x1f680,
            0x1f900, 0x1fa70, 0x20000, 0x2fa1d, 0x30000, 0xe0001, 0xe0100,
        ]
        let arguments = samples.map { "\(String($0, radix: 16)):\(CharacterWidth.width($0))" }.joined(separator: " ")
        try await self.withSession { transport, recorder in
            #expect(await recorder.waitForPrompt())
            let function =
                "check() { bad=; for p in \"$@\"; do cp=${p%%:*}; want=${p##*:}; printf '\\r\\033[Ka'; printf \"\\\\U$cp\"; printf '\\033[6n'; "
                + "IFS='[;' read -rs -t 3 -d R _ _ col; got=$((col-2)); [ \"$got\" = \"$want\" ] || bad=\"$bad $cp=$got\"; done; "
                + "printf '\\r\\033[K'; clear; echo \"WIDTHS $# bad:$bad END\"; }"
            try await self.type(function + "\r", into: transport)
            try await self.type("clear; check \(arguments)\r", into: transport)
            #expect(await recorder.wait(timeout: .seconds(30)) { $0.lines.contains { $0.hasPrefix("WIDTHS") && $0.hasSuffix("END") } })
            let line = recorder.lines.first { $0.hasPrefix("WIDTHS") } ?? ""
            #expect(line == "WIDTHS \(samples.count) bad: END", "the server counts differently: \(line)")
        }
    }
}
