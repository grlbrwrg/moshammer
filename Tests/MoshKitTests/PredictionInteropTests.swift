import Foundation
import Testing
import Transport

@testable import MoshKit

/// Local echo prediction (ADR 0020) against stock mosh-server 1.4.0: typed characters are
/// on screen long before the server's echo on a slow link, nothing is shown where the
/// remote program does not echo, and the screen ends as the server's.
///
/// The link delay comes from a relay in the test process (60 ms each way unless said
/// otherwise), so these tests change nothing container-wide.
extension MoshInteropTests {
    /// Types `text` one character at a time and measures, for each, how long it took
    /// until the terminal showed the line ending in everything typed so far. A space
    /// cannot be seen at the end of a line and is not measured.
    func typeAndTime(
        _ text: String, after prefix: String, into transport: MoshTransport, _ recorder: MoshRecorder,
        gap: Duration = .milliseconds(150), timeout: Duration = .seconds(3)
    ) async throws -> [Double] {
        var latencies: [Double] = []
        var typed = prefix
        let clock = ContinuousClock()
        for character in text {
            typed.append(character)
            let start = clock.now
            try await self.type(String(character), into: transport)
            if character != " " {
                while !recorder.screen.lastLine.hasSuffix(typed), clock.now - start < timeout {
                    try await Task.sleep(for: .milliseconds(1))
                }
                let elapsed = clock.now - start
                latencies.append(Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
            }
            try await Task.sleep(for: gap)
        }
        return latencies
    }

    func predictionStatistics(_ transport: MoshTransport) async -> PredictiveEcho.Statistics {
        await transport.statisticsForTesting()?.prediction ?? PredictiveEcho.Statistics()
    }

    /// Everything typed was acknowledged: no guess is left on the terminal.
    func expectNoGuessesLeft(_ transport: MoshTransport, _ step: String) async throws {
        var same = false
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline {
            if let status = await transport.screenStatusForTesting(), status.screen != nil, status.displayed == status.screen {
                same = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(same, "\(step): guesses are left on the screen")
    }

    @Test func typingAtAPromptIsShownAtOnceOnASlowLink() async throws {
        try await self.withDelayedSession(milliseconds: 60) { transport, recorder in
            #expect(await recorder.waitForPrompt())
            // A few frames, so that the round-trip estimate is there.
            try await self.type("\r", into: transport)
            try await Task.sleep(for: .milliseconds(1200))
            #expect(await recorder.waitForPrompt())
            let roundTrip = try #require(await transport.screenStatusForTesting()?.smoothedRoundTrip)
            #expect(roundTrip > 100, "the relay does not delay: \(roundTrip) ms")

            // The first character of a line waits for the server: nothing was confirmed here yet.
            let first = try await self.typeAndTime("e", after: "$ ", into: transport, recorder, gap: .milliseconds(500))
            #expect(first[0] > 100, "the first character came before the server can have answered: \(first[0]) ms")
            // After that every character is on screen at once.
            let latencies = try await self.typeAndTime("cho hi-$((20+3))", after: "$ e", into: transport, recorder)
            let sorted = latencies.sorted()
            print("prediction interop: typed characters visible after median \(sorted[sorted.count / 2]) ms, max \(sorted.last ?? 0) ms at a round trip of \(roundTrip) ms")
            #expect(sorted[sorted.count / 2] < 20, "median \(sorted[sorted.count / 2]) ms")
            #expect((sorted.last ?? 1000) < 60, "\(latencies)")

            try await self.type("\r", into: transport)
            try await self.expectModelMatchesScreen(transport, recorder, marker: "hi-23", "after the command")
            try await self.expectNoGuessesLeft(transport, "after the command")
            let statistics = await self.predictionStatistics(transport)
            #expect(statistics.guessesShown >= 14, "\(statistics)")
            #expect(statistics.glitches == 0, "\(statistics)")

            // Editing: backspace and typing inside the line, then the result of running it.
            _ = try await self.typeAndTime("e", after: "$ ", into: transport, recorder, gap: .milliseconds(500))
            _ = try await self.typeAndTime("cho ab-$((1+1))x", after: "$ e", into: transport, recorder)
            try await self.type("\u{7f}", into: transport)
            try await Task.sleep(for: .milliseconds(150))
            for key in ["\u{1b}[D", "\u{1b}[D", "\u{1b}[D", "Q"] {
                try await self.type(key, into: transport)
                try await Task.sleep(for: .milliseconds(150))
            }
            try await self.type("\r", into: transport)
            try await self.expectModelMatchesScreen(transport, recorder, marker: "ab-$((1+Q1))", "after editing")
            try await self.expectNoGuessesLeft(transport, "after editing")
            #expect(await self.predictionStatistics(transport).glitches == 0)
        }
    }

    @Test func onAFastLinkNothingIsGuessedOntoTheScreen() async throws {
        try await self.withSession { transport, recorder in
            #expect(await recorder.waitForPrompt())
            try await self.type("\r", into: transport)
            try await Task.sleep(for: .milliseconds(800))
            _ = try await self.typeAndTime("echo fast-$((2+2))", after: "$ ", into: transport, recorder, gap: .milliseconds(80))
            try await self.type("\r", into: transport)
            #expect(await recorder.waitForScreen("fast-4"))
            let statistics = try #require(await transport.statisticsForTesting())
            #expect(statistics.prediction.guessesMade >= 15)
            #expect(statistics.prediction.guessesShown == 0, "\(statistics.prediction)")
            #expect(statistics.predictionUpdates == 0)
        }
    }

    /// `read -s`: the keys reach the program, the screen does not change. Not one typed
    /// character may appear, although typing was being shown a moment before.
    @Test func whatIsTypedIntoASilentReadIsNeverShown() async throws {
        try await self.withDelayedSession(milliseconds: 60) { transport, recorder in
            #expect(await recorder.waitForPrompt())
            try await self.type("\r", into: transport)
            try await Task.sleep(for: .milliseconds(1200))
            _ = try await self.typeAndTime("r", after: "$ ", into: transport, recorder, gap: .milliseconds(500))
            let latencies = try await self.typeAndTime("ead -s pw; echo got-${#pw}", after: "$ r", into: transport, recorder)
            #expect((latencies.max() ?? 1000) < 60, "typing was not being predicted: \(latencies)")
            try await self.type("\r", into: transport)
            try await Task.sleep(for: .milliseconds(700))

            let before = await self.predictionStatistics(transport)
            let mark = recorder.byteCount
            let secret = "qzvkyjxw"
            for character in secret {
                try await self.type(String(character), into: transport)
                try await Task.sleep(for: .milliseconds(140))
            }
            // The server acknowledges the echo of keys that printed nothing (an otherwise
            // empty frame, about 50 ms after it passed them on): that is what judges the
            // guesses, well before any timeout of ours (rule E-4).
            try await Task.sleep(for: .milliseconds(350))
            let status = try #require(await transport.screenStatusForTesting())
            #expect(status.echoAcknowledged == status.inputAcknowledged, "\(String(describing: status.echoAcknowledged)) \(status.inputAcknowledged)")
            #expect(status.upcomingInputState == status.inputAcknowledged + 1)
            let judged = await self.predictionStatistics(transport)
            #expect(judged.guessesWrong >= before.guessesWrong + 3, "\(before) \(judged)")
            try await Task.sleep(for: .milliseconds(600))
            let since = Array(recorder.raw.utf8).dropFirst(mark)
            #expect(!since.contains { secret.utf8.contains($0) }, "a typed character reached the terminal")
            let after = await self.predictionStatistics(transport)
            #expect(after.guessesShown == before.guessesShown, "\(before) \(after)")
            #expect(after.glitches == before.glitches)
            try await self.type("\r", into: transport)
            try await self.expectModelMatchesScreen(transport, recorder, marker: "got-8", "after the silent read")
            try await self.expectNoGuessesLeft(transport, "after the silent read")
        }
    }

    /// A full-screen program with modes, like an editor: keys that are commands (no
    /// echo) and keys that are text (echo at the cursor). Nothing of the first kind is
    /// shown, the second kind is predicted once it was seen to echo, and the screen ends
    /// as the server's. (`vim` is not in the test image; this is a stand-in in Perl.)
    static let modalEditor = #"""
        $| = 1;
        system("stty raw -echo");
        my ($r, $c, $ins) = (3, 1, 0);
        sub status { print "\e[24;1H" . $_[0] . "\e[K\e[$r;${c}H"; }
        print "\e[2J\e[H~ modal editor\r\n";
        status("-- NORMAL --");
        while (sysread(STDIN, my $k, 1)) {
          if ($ins) {
            if ($k eq "\e") { $ins = 0; status("-- NORMAL --"); }
            elsif ($k eq "\r") { $r++; $c = 1; print "\e[$r;${c}H"; }
            elsif ($k eq "\x7f") { if ($c > 1) { $c--; print "\b \b"; } }
            else { print $k; $c++; }
          } else {
            if ($k eq "i") { $ins = 1; status("-- INSERT --"); }
            elsif ($k eq "q") { last; }
            elsif ($k eq "j") { $r++; print "\e[$r;${c}H"; }
            elsif ($k eq "x") { status("deleted"); }
          }
        }
        print "\e[2J\e[H";
        system("stty sane");
        """#

    @Test func aModalFullScreenProgramEndsWithTheRightScreen() async throws {
        let script = "$HOME/.moshkit-modal-\(UInt32.random(in: 0..<UInt32.max)).pl"
        let encoded = Data(Self.modalEditor.utf8).base64EncodedString()
        #expect(try await MoshInterop.remote("printf %s '\(encoded)' | base64 -d > \"\(script)\"").exitStatus == 0)
        defer { Task { try? await MoshInterop.remote("rm -f \"\(script)\"") } }

        try await self.withDelayedSession(milliseconds: 60) { transport, recorder in
            #expect(await recorder.waitForPrompt())
            try await self.type("perl \(script)\r", into: transport)
            #expect(await recorder.waitForScreen("-- NORMAL --"))
            try await Task.sleep(for: .milliseconds(800))

            // Command mode: nothing of this may show as text.
            let mark = recorder.byteCount
            for key in ["x", "j", "j", "x"] {
                try await self.type(key, into: transport)
                try await Task.sleep(for: .milliseconds(140))
            }
            try await Task.sleep(for: .milliseconds(600))
            #expect(!recorder.lines.contains { $0.contains("xj") || $0.hasSuffix("x") })
            let commands = await self.predictionStatistics(transport)
            #expect(commands.guessesShown == 0, "\(commands)")
            #expect(recorder.byteCount > mark)

            // Insert mode: text, predicted after its first confirmed character.
            try await self.type("i", into: transport)
            #expect(await recorder.waitForScreen("-- INSERT --"))
            try await Task.sleep(for: .milliseconds(400))
            for character in "hello modal world" {
                try await self.type(String(character), into: transport)
                try await Task.sleep(for: .milliseconds(120))
            }
            try await self.type("\u{7f}\u{7f}", into: transport)
            try await Task.sleep(for: .milliseconds(200))
            try await self.type("\rsecond line", into: transport)
            try await Task.sleep(for: .milliseconds(300))
            try await self.type("\u{1b}", into: transport)
            try await Task.sleep(for: .milliseconds(150))
            try await self.type("x", into: transport)
            try await self.expectModelMatchesScreen(transport, recorder, marker: "deleted", "in the editor")
            try await self.expectNoGuessesLeft(transport, "in the editor")
            #expect(recorder.lines[4] == "hello modal wor", "\(recorder.lines.prefix(7))")
            #expect(recorder.lines[5] == "second line")
            let statistics = await self.predictionStatistics(transport)
            #expect(statistics.guessesShown >= 10, "\(statistics)")
            #expect(statistics.glitches == 0, "\(statistics)")

            try await self.type("q", into: transport)
            #expect(await recorder.waitForPrompt(), "\(recorder.lines.filter { !$0.isEmpty })")
            try await self.type("echo back-$((4+4))\r", into: transport)
            try await self.expectModelMatchesScreen(transport, recorder, marker: "back-8", "back at the prompt")
            try await self.expectNoGuessesLeft(transport, "back at the prompt")
        }
    }

    /// `less`: commands without echo, and a search whose pattern is echoed in the last row.
    @Test func aSearchInLessEndsWithTheRightScreen() async throws {
        try await self.withDelayedSession(milliseconds: 60) { transport, recorder in
            #expect(await recorder.waitForPrompt())
            try await self.type("seq 1000 1300 | less\r", into: transport)
            #expect(await recorder.waitForScreen("1022"))
            try await Task.sleep(for: .milliseconds(700))
            for key in ["j", "j", " ", "/", "1", "2", "5", "0"] {
                try await self.type(key, into: transport)
                try await Task.sleep(for: .milliseconds(140))
            }
            try await Task.sleep(for: .milliseconds(400))
            // The pattern is echoed in the last row.
            #expect(await recorder.wait { $0.lines.last == "/1250" }, "\(recorder.lines.suffix(2))")
            try await self.type("\r", into: transport)
            #expect(await recorder.wait { $0.lines.first == "1250" }, "\(recorder.lines.prefix(3))")
            try await self.expectModelMatchesScreen(transport, recorder, marker: "1250", "after the search")
            try await self.expectNoGuessesLeft(transport, "after the search")
            #expect(recorder.lines.first == "1250", "\(recorder.lines.prefix(3))")
            try await self.type("q", into: transport)
            #expect(await recorder.waitForPrompt())
            try await self.type("echo done-$((5+5))\r", into: transport)
            try await self.expectModelMatchesScreen(transport, recorder, marker: "done-10", "back at the prompt")
            try await self.expectNoGuessesLeft(transport, "back at the prompt")
        }
    }

    /// Zellij, what the app is for: typing at the shell in a pane is predicted, the pane's
    /// frame is never typed over, and the screen ends as the server's.
    @Test func typingInAZellijPaneIsPredictedAndEndsRight() async throws {
        let name = "prediction-\(UInt32.random(in: 0..<1_000_000))"
        try await self.withDelayedSession(milliseconds: 60, cols: 84, rows: 40) { transport, recorder in
            #expect(await recorder.waitForPrompt())
            try await self.type("zellij attach -c \(name)\r", into: transport)
            #expect(await recorder.wait(timeout: .seconds(20)) { $0.lines.contains { $0.contains("Zellij") } })
            try await Task.sleep(for: .milliseconds(2500))
            try await self.type("\u{1b}", into: transport)
            try await Task.sleep(for: .milliseconds(1200))
            for character in "echo pane-$((6*7))-typed" {
                try await self.type(String(character), into: transport)
                try await Task.sleep(for: .milliseconds(130))
            }
            try await Task.sleep(for: .milliseconds(300))
            let typed = await self.predictionStatistics(transport)
            print("prediction interop, Zellij pane: \(typed)")
            #expect(typed.guessesShown >= 12, "\(typed)")
            try await self.type("\r", into: transport)
            try await self.expectModelMatchesScreen(transport, recorder, marker: "pane-42-typed", "in the pane")
            try await self.expectNoGuessesLeft(transport, "in the pane")
            #expect(await self.predictionStatistics(transport).glitches == 0)
            try await self.type("\u{11}", into: transport)
            try await Task.sleep(for: .milliseconds(1000))
        }
        _ = try? await MoshInterop.remote("zellij kill-session \(name) 2>/dev/null; zellij delete-session \(name) 2>/dev/null; true")
    }

    /// Turning the setting off in a running session takes guesses back and stops guessing.
    @Test func thePredictionSettingAppliesToARunningSession() async throws {
        try await self.withDelayedSession(milliseconds: 60) { transport, recorder in
            #expect(await recorder.waitForPrompt())
            try await self.type("\r", into: transport)
            try await Task.sleep(for: .milliseconds(1200))
            _ = try await self.typeAndTime("e", after: "$ ", into: transport, recorder, gap: .milliseconds(500))
            let on = try await self.typeAndTime("cho", after: "$ e", into: transport, recorder)
            #expect((on.max() ?? 1000) < 60, "\(on)")
            await transport.setPrediction(.never)
            let off = try await self.typeAndTime(" off", after: "$ echo", into: transport, recorder)
            #expect((off.min() ?? 0) > 100, "\(off)")
            await transport.setPrediction(.always)
            try await Task.sleep(for: .milliseconds(300))
            _ = try await self.typeAndTime("-", after: "$ echo off", into: transport, recorder, gap: .milliseconds(500))
            let again = try await self.typeAndTime("on-$((3*3))", after: "$ echo off-", into: transport, recorder)
            #expect((again.max() ?? 1000) < 60, "\(again)")
            try await self.type("\r", into: transport)
            try await self.expectModelMatchesScreen(transport, recorder, marker: "off-on-9", "after the command")
            try await self.expectNoGuessesLeft(transport, "after the command")
        }
    }
}

// MARK: Benchmark

extension MoshInteropTests {
    /// Time from a key to the moment it is on screen, with prediction off, adaptive and
    /// always, at the link delays of `MOSHAMMER_BENCH_DELAYS` (default `0,20`; the table in
    /// `docs/mosh.md` is `0,20,60`): our client, and the stock client in the same modes
    /// (`MOSH_PREDICTION_DISPLAY`, observed in a pty). Typed into `cat`, where the kernel
    /// echoes every key: the schedule of `keystrokeEchoLatency`. One test per client, so
    /// that each stays inside the suite's time limit.
    @Test(
        .enabled(
            if: MoshInterop.enabled && MoshInterop.containerExec != nil, "needs podman/docker exec for tc netem"),
        arguments: MoshInteropTests.benchmarkDelays.flatMap { [PredictionBenchCase(delay: $0, stock: false), PredictionBenchCase(delay: $0, stock: true)] })
    func predictionDisplayLatency(_ bench: PredictionBenchCase) async throws {
        guard !bench.stock || LatencyBench.stockClientAvailable else { return }
        let delay = bench.delay
        await MoshInterop.killAllServers()
        try MoshInterop.setNetem(delay > 0 ? "delay \(delay)ms" : nil)
        defer { try? MoshInterop.setNetem(nil) }
        let settle = Duration.milliseconds(1500 + 8 * delay)
        var runs: [LatencyBench.Run] = []
        do {
            for mode in [MoshPrediction.never, .adaptive, .always] {
                if bench.stock {
                    runs.append(try await LatencyBench.runStockClient(settle: settle, prediction: mode.rawValue, name: "stock \(mode.rawValue)"))
                } else {
                    runs.append(try await LatencyBench.runMoshKit(settle: settle, prediction: mode, name: "MoshKit \(mode.rawValue)"))
                }
                await MoshInterop.killAllServers()
            }
        } catch {
            await MoshInterop.killAllServers()
            throw error
        }
        var lines = ["== Key → visible, netem delay \(delay) ms one way, milliseconds: median / p95 (keys not seen) =="]
        let phases = ["300ms", "80ms", "15ms", "idle"]
        lines.append("client".padding(toLength: 18, withPad: " ", startingAt: 0) + phases.map { $0.padding(toLength: 22, withPad: " ", startingAt: 0) }.joined())
        for run in runs {
            var line = run.name.padding(toLength: 18, withPad: " ", startingAt: 0)
            for phase in phases {
                let summary = LatencyBench.visible(run, phase: phase)
                let cell = String(format: "%.1f / %.1f", summary.median, summary.p95) + (summary.missing > 0 ? " (\(summary.missing))" : "")
                line += cell.padding(toLength: 22, withPad: " ", startingAt: 0)
            }
            line += "updates that underline: \(run.underlinedUpdates)"
            lines.append(line)
        }
        print(lines.joined(separator: "\n"))
        // The stock client's numbers are what was observed; ours have to hold.
        guard !bench.stock else { return }

        let off = LatencyBench.visible(runs[0], phase: "300ms")
        let adaptive = LatencyBench.visible(runs[1], phase: "300ms")
        let always = LatencyBench.visible(runs[2], phase: "300ms")
        #expect(off.missing == 0 && adaptive.missing == 0 && always.missing == 0)
        // `always`: a key is on screen at once on any link (all but the first of a line).
        #expect(always.median < 15, "always: \(always.median) ms")
        // Without prediction a Mosh echo takes the round trip plus the server's 10 ms.
        #expect(off.median > Double(2 * delay) + 5, "never: \(off.median) ms")
        if Double(2 * delay) > MoshCore.Config().predictionLimits.showAbove {
            #expect(adaptive.median < 15, "adaptive at \(delay) ms: \(adaptive.median) ms")
        } else if delay == 0 {
            // A fast link: adaptive is the server's echo, as without prediction.
            #expect(abs(adaptive.median - off.median) < 12, "adaptive \(adaptive.median) ms against \(off.median) ms")
        }
    }
}

struct PredictionBenchCase: Sendable, CustomTestStringConvertible {
    var delay: Int
    var stock: Bool
    var testDescription: String { "\(delay) ms, \(self.stock ? "stock client" : "MoshKit")" }
}
