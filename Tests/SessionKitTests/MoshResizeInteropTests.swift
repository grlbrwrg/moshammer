import Foundation
import MoshKit
import MoshammerConfig
import TerminalCore
import Testing
import Transport

@testable import SessionKit

/// Resizes of a Mosh session while output flows, through the real stack
/// (`MoshSessionTransport` → `TerminalSessionPump` → `GhosttyTerminalEngine`) against stock
/// mosh-server 1.4.
///
/// The question: Mosh host diffs describe the server's screen at the server's size. The
/// pump resizes the local engine as soon as the view changes, before the server knows. Can
/// that leave the engine's screen different from the server's for good?
///
/// The remote program redraws a known full screen on every `SIGWINCH` and keeps a counter
/// running, so the expected screen for any size is known without asking the server.
///
/// Runs only with `MOSHAMMER_INTEROP=1` and the docker test server up.
@Suite(
    .enabled(if: ProcessInfo.processInfo.environment["MOSHAMMER_INTEROP"] == "1"), .serialized,
    .timeLimit(.minutes(4)))
struct MoshResizeInteropTests {
    typealias SSH = SessionLifecycleInteropTests
    typealias Mosh = MoshSessionInteropTests

    /// Draws `rows - 1` numbered rows and a last row, again on every size change, and
    /// updates a counter in row 3 about 30 times per second.
    static let program = #"""
        # What bash itself complains about goes to a file the test reports.
        exec 2>> "$0.err"
        # No command, process or arithmetic substitution anywhere in this program: bash 5.2 was seen to
        # end the script with "trap: unexpected EOF while looking for matching `)'" when
        # the WINCH trap ran while it was reading one (about one run in ten). The size
        # goes through a file instead; a read that brings anything but two numbers is
        # skipped (`stty` can be interrupted).
        size() {
          SR=
          SC=
          stty size > "$0.size" 2> /dev/null
          read -r SR SC < "$0.size"
          case "$SR$SC" in '' | *[!0-9]*) return 1 ;; esac
          [ -n "$SR" ] && [ -n "$SC" ]
        }
        draw() {
          size || { dirty=1; return 0; }
          R=$SR
          C=$SC
          local pad width
          ((width = C - 24))
          printf -v pad '%*s' "$width" ''
          pad=${pad// /=}
          printf '\033[2J\033[H'
          for ((i = 1; i < R; i++)); do
            printf 'row %02d of %dx%d %s\r\n' "$i" "$R" "$C" "$pad"
          done
          ((draws += 1))
          printf 'last row %dx%d draws=%d' "$R" "$C" "$draws"
          # For the test, should the screen be wrong: what was drawn last, and for which size.
          size && echo "$R $C $draws $SR $SC" > "$0.state"
        }
        # The handler only notes the change: a signal that arrives while drawing is not
        # lost, the loop draws again with the size of that moment. It is needed: a size that
        # changes and comes back between two rounds must still cause a redraw.
        dirty=1
        draws=0
        R=0
        C=0
        trap 'dirty=1' WINCH
        n=0
        while :; do
          # Under load bash was seen to miss a WINCH that arrived while it drew (the pty
          # had the new size, the program never redrew): compare the size as well.
          if size && [ "$SR $SC" != "$R $C" ]; then dirty=1; fi
          if [ "$dirty" = 1 ]; then dirty=0; draw; fi
          ((n = (n + 1) % 100000))
          printf '\033[3;30Htick%05d\033[1;1H' "$n"
          sleep 0.03
        done
        """#

    static func expectedRows(_ size: TerminalSize) -> [String] {
        var rows: [String] = []
        for index in 1..<size.rows {
            let number = index < 10 ? "0\(index)" : "\(index)"
            rows.append("row \(number) of \(size.rows)x\(size.cols) " + String(repeating: "=", count: max(0, size.cols - 24)))
        }
        rows.append("last row \(size.rows)x\(size.cols)")
        return rows
    }

    /// One transport with its pump and engine, as the app wires them.
    final class Leg: Sendable {
        let engine: GhosttyTerminalEngine
        let pump: TerminalSessionPump
        let state = MoshLatencyInteropTests.Box(ConnectionState.idle)

        init(transport: any TerminalTransport, size: TerminalSize) throws {
            let engine = try GhosttyTerminalEngine(cols: size.cols, rows: size.rows)
            self.engine = engine
            let state = self.state
            self.pump = TerminalSessionPump(
                engine: engine, transport: transport, initialSize: size,
                callbacks: .init(onState: { next in state.withLock { $0 = next } }))
        }

        /// The engine's rows with the running counter replaced by what was under it.
        var rows: [String] {
            guard let state = try? self.engine.makeRenderState() else { return [] }
            state.update(honoringRenderHold: false)
            return state.rows().map { row in
                var text = row.text
                while text.hasSuffix(" ") { text.removeLast() }
                if let range = text.range(of: #"tick[0-9]{5}"#, options: .regularExpression) {
                    text.replaceSubrange(range, with: "=========")
                }
                if let range = text.range(of: #" draws=[0-9]+"#, options: .regularExpression) {
                    text.removeSubrange(range)
                }
                return text
            }
        }

        /// How often the remote program has drawn its screen, when that is visible.
        var draws: Int? {
            guard let state = try? self.engine.makeRenderState() else { return nil }
            state.update(honoringRenderHold: false)
            for row in state.rows() {
                if let range = row.text.range(of: #"draws=[0-9]+"#, options: .regularExpression) {
                    return Int(row.text[range].dropFirst(6))
                }
            }
            return nil
        }

        /// Rows that differ from the expected screen, as "row: shown | expected".
        func differences(size: TerminalSize) -> [String] {
            let shown = self.rows
            let expected = MoshResizeInteropTests.expectedRows(size)
            var result: [String] = []
            if shown.count != expected.count { result.append("\(shown.count) rows shown, \(expected.count) expected") }
            for index in 0..<min(shown.count, expected.count) where shown[index] != expected[index] {
                result.append("\(index + 1): \(shown[index].prefix(40)) | \(expected[index].prefix(40))")
            }
            return result
        }

        func settled(size: TerminalSize, timeout: Duration = .seconds(8)) async -> [String] {
            let deadline = ContinuousClock.now + timeout
            var last = self.differences(size: size)
            while !last.isEmpty, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
                last = self.differences(size: size)
            }
            return last
        }
    }

    struct Scenario: Sendable {
        var name: String
        /// Sizes applied one after the other, each followed by a pause in milliseconds.
        var steps: [(cols: Int, rows: Int, pause: Int)]
    }

    static let home = TerminalSize(cols: 100, rows: 30)

    static let scenarios: [Scenario] = {
        var list: [Scenario] = []
        for pause in [0, 5, 20, 60, 150] {
            list.append(Scenario(name: "keyboard: rows 30 → 18 → 30, \(pause) ms apart", steps: [(100, 18, pause), (100, 30, 0)]))
            list.append(Scenario(name: "narrower and back: cols 100 → 70 → 100, \(pause) ms apart", steps: [(70, 30, pause), (100, 30, 0)]))
            list.append(
                Scenario(
                    name: "pinch: five sizes and back, \(pause) ms apart",
                    steps: [(96, 29, pause), (90, 27, pause), (84, 25, pause), (90, 27, pause), (96, 29, pause), (100, 30, 0)]))
        }
        list.append(Scenario(name: "to another size: 100x30 → 80x24", steps: [(80, 24, 0)]))
        list.append(Scenario(name: "and back in two quick steps: 80x24 → 120x40 → 100x30", steps: [(120, 40, 3), (100, 30, 0)]))
        return list
    }()

    /// Runs every scenario on `leg`; returns one line per scenario that ended wrong.
    static func run(_ leg: Leg, script: String) async throws -> [String] {
        var failures: [String] = []
        leg.pump.start()
        try await eventually(timeout: .seconds(40)) { leg.state.withLock { $0 } == .connected }
        let start = await leg.settled(size: Self.home, timeout: .seconds(15))
        #expect(start.isEmpty, "the first screen: \(start)")

        var size = Self.home
        for scenario in Self.scenarios {
            let drawsBefore = leg.draws
            for step in scenario.steps {
                size = TerminalSize(cols: step.cols, rows: step.rows)
                #expect(leg.pump.resize(cols: step.cols, rows: step.rows, cellWidthPx: 8, cellHeightPx: 16))
                if step.pause > 0 { try await Task.sleep(for: .milliseconds(step.pause)) }
            }
            let differences = await leg.settled(size: size)
            guard !differences.isEmpty else { continue }
            let redraws = leg.draws.flatMap { now in drawsBefore.map { String(now - $0) } } ?? "?"
            let drawn = (try? await SSH.run("cat \"\(script).state\""))?.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
            let complaints = (try? await SSH.run("tail -c 400 \"\(script).err\""))?.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            failures.append(
                "\(scenario.name): \(differences.count) rows differ; the remote program redrew \(redraws) times "
                    + "(its last draw: rows cols count, then the size now: \(drawn)); e.g. \(differences.prefix(1))"
                    + (complaints.isEmpty ? "" : "; the program's stderr: \(complaints)"))
            // Start the next scenario from a correct screen: a real size change repaints.
            leg.pump.resize(cols: size.cols - 1, rows: size.rows, cellWidthPx: 8, cellHeightPx: 16)
            try await Task.sleep(for: .milliseconds(700))
            leg.pump.resize(cols: size.cols, rows: size.rows, cellWidthPx: 8, cellHeightPx: 16)
            let repaired = await leg.settled(size: size)
            if !repaired.isEmpty {
                let before = leg.pump.counters.snapshot
                try await Task.sleep(for: .seconds(1))
                let after = leg.pump.counters.snapshot
                failures.append(
                    "  … and a slow resize did not repair it: \(repaired.prefix(2)); state \(leg.state.withLock { $0 }), "
                        + "engine \(leg.engine.size), bytes in 1 s: \(after.bytesReceived - before.bytesReceived) received, \(after.bytesSent - before.bytesSent) sent")
            }
        }
        return failures
    }

    static func installProgram(_ tag: String) async throws -> String {
        let script = "$HOME/.mshm/resize-\(tag).sh"
        let encoded = Data(Self.program.utf8).base64EncodedString()
        let written = try await SSH.run("mkdir -p \"$HOME/.mshm\" && printf %s '\(encoded)' | base64 -d > \"\(script)\"")
        #expect(written.exitStatus == 0)
        return script
    }

    /// Sizes that follow each other without any pause can be overtaken in the pump before
    /// they were sent: then the engine was resized there and back, the remote side heard
    /// nothing and nobody repaints. That is not the transport's doing (it happens over SSH
    /// too) and is recorded as a known issue; everything else must be right.
    static func check(_ failures: [String]) {
        let scenarios = failures.filter { !$0.hasPrefix("  ") }
        let unsent = scenarios.filter { $0.contains(", 0 ms apart") }
        let others = scenarios.filter { !$0.contains(", 0 ms apart") }
        #expect(others.isEmpty, "\(others.joined(separator: "\n"))")
        withKnownIssue("sizes overtaken before they were sent leave the engine resized there and back", isIntermittent: true) {
            #expect(unsent.isEmpty, "\(unsent.joined(separator: "\n"))")
        }
    }

    static func report(_ name: String, _ failures: [String]) {
        let wrong = failures.filter { !$0.hasPrefix("  ") }.count
        print("== \(name): \(Self.scenarios.count - wrong) of \(Self.scenarios.count) resize scenarios ended with the right screen")
        for failure in failures { print("   " + failure) }
    }

    /// The control: over SSH the remote program's own redraw reaches the engine, so every
    /// scenario ends right. (It also shows that the test program is a sound ground truth.)
    @Test func overSSHEveryResizeScenarioEndsWithTheRightScreen() async throws {
        let tag = Mosh.tag()
        let script = try await Self.installProgram(tag)
        var connection = SSH.connection
        connection.authMethods = [.password(.fixed("tester"))]
        let leg = try Leg(
            transport: SSHTransport(
                connection: connection,
                terminal: SSHTerminalConfig(
                    cols: Self.home.cols, rows: Self.home.rows, startupCommand: SSHStartupCommand("bash \(script)")),
                hostKeyVerifier: SSH.verifier()),
            size: Self.home)
        let failures: [String]
        do {
            failures = try await Self.run(leg, script: script)
        } catch {
            await leg.pump.close()
            throw error
        }
        await leg.pump.close()
        _ = try? await SSH.run("rm -f \"\(script)\" \"\(script).state\"")
        Self.report("SSH", failures)
        Self.check(failures)
    }

    /// Every scenario must end with the engine showing exactly what the remote program
    /// drew for the final size.
    @Test func overMoshEveryResizeScenarioEndsWithTheRightScreen() async throws {
        try await Self.runOverMosh(name: "Mosh")
    }

    /// The same on a link with 30 ms each way. The remote program updates its counter 30
    /// times a second, so the server's frames are built on states the engine has left:
    /// most of what the engine gets are MoshKit's own diffs between its copies of the
    /// host's screens (ADR 0019), also the repaints after a size change.
    @Test(.enabled(if: MoshResizeInteropTests.containerExec != nil, "needs podman/docker exec for tc netem"))
    func overMoshOnASlowLinkEveryResizeScenarioEndsWithTheRightScreen() async throws {
        try Self.setNetem("delay 30ms")
        defer { try? Self.setNetem(nil) }
        try await Self.runOverMosh(name: "Mosh, 30 ms each way")
    }

    static func runOverMosh(name: String) async throws {
        let tag = Mosh.tag()
        let script = try await Self.installProgram(tag)
        var connection = SSH.connection
        connection.authMethods = [.password(.fixed("tester"))]
        let settings = MoshSettings(serverCommand: try await Mosh.serverCommand(), udpPortRange: Mosh.forwardedPorts)
        let startup = SSHStartupCommand("bash \(script) # \(tag)")
        let transport = MoshSessionTransport(
            legs: .live(
                connection: connection, server: MoshSessionPolicy.serverConfig(settings: settings, startup: startup),
                terminal: SSHTerminalConfig(cols: Self.home.cols, rows: Self.home.rows, startupCommand: startup),
                hostKeyVerifier: SSH.verifier()),
            resumesRemoteSession: false)
        let leg = try Leg(transport: transport, size: Self.home)
        let failures: [String]
        do {
            failures = try await Self.run(leg, script: script)
            #expect(transport.isRoaming, "over Mosh, not the SSH fallback: \(String(describing: transport.fallback))")
        } catch {
            await leg.pump.close()
            await Mosh.killServers(tag)
            throw error
        }
        await leg.pump.close()
        await Mosh.killServers(tag)
        _ = try? await SSH.run("rm -f \"\(script)\" \"\(script).state\"")
        Self.report(name, failures)
        Self.check(failures)
    }

    // MARK: Link shaping (root inside the test container)

    /// `podman exec <container>` or `docker exec <container>`; `nil` when neither works.
    static let containerExec: [String]? = {
        let environment = ProcessInfo.processInfo.environment
        if let override = environment["MOSHAMMER_CONTAINER_EXEC"] {
            let words = override.split(separator: " ").map(String.init)
            return words.isEmpty ? nil : words
        }
        let container = environment["MOSHAMMER_CONTAINER"] ?? "moshammer-testserver"
        for tool in ["podman", "docker"] {
            for directory in (environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":") {
                let path = "\(directory)/\(tool)"
                guard FileManager.default.isExecutableFile(atPath: path) else { continue }
                if (try? Self.runProcess([path, "exec", container, "true"])) == 0 { return [path, "exec", container] }
            }
        }
        return nil
    }()

    static func runProcess(_ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: arguments[0])
        process.arguments = Array(arguments.dropFirst())
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// `tc netem` on the devices the Mosh datagrams pass (as in the MoshKit interop tests).
    static func setNetem(_ rule: String?) throws {
        guard let exec = Self.containerExec else { return }
        let devices = "lo $(ip -o route show default | awk '{print $5; exit}')"
        let command =
            rule.map { "for d in \(devices); do tc qdisc replace dev $d root netem \($0) || exit 1; done" }
            ?? "for d in \(devices); do tc qdisc del dev $d root 2>/dev/null; done; true"
        _ = try Self.runProcess(exec + ["sh", "-c", command])
    }
}
