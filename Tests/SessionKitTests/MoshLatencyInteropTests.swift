import Foundation
import MoshKit
import MoshammerConfig
import Synchronization
import TerminalCore
import Testing
import Transport

@testable import SessionKit

/// Keystroke → echo latency through the app's path: `TerminalSessionPump.sendInput` → write
/// queue → transport → server → transport output → engine `feed`. Measured for a Mosh
/// profile's transport (`MoshSessionTransport` over `MoshTransport`) and for `SSHTransport`,
/// key by key in turns, so both see the same link at the same time.
///
/// The wire-level numbers, the stock client and added link delay are in MoshKit's
/// `keystrokeEchoLatency` benchmark; this one catches delay added by the glue.
///
/// Runs only with `MOSHAMMER_INTEROP=1` and the docker test server up.
@Suite(
    .enabled(if: ProcessInfo.processInfo.environment["MOSHAMMER_INTEROP"] == "1"), .serialized,
    .timeLimit(.minutes(3)))
struct MoshLatencyInteropTests {
    typealias SSH = SessionLifecycleInteropTests
    typealias Mosh = MoshSessionInteropTests

    final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value
        init(_ value: Value) { self.value = value }
        func withLock<T>(_ body: (inout Value) -> T) -> T { self.lock.withLock { body(&self.value) } }
    }

    /// One transport with its pump and engine; `fed` is when output last reached the engine
    /// after the latch was armed.
    final class Leg: Sendable {
        let engine: GhosttyTerminalEngine
        let pump: TerminalSessionPump
        let fed = Box<ContinuousClock.Instant?>(nil)
        let state = Box(ConnectionState.idle)

        init(transport: any TerminalTransport, size: TerminalSize) throws {
            let engine = try GhosttyTerminalEngine(cols: size.cols, rows: size.rows)
            self.engine = engine
            let fed = self.fed
            let state = self.state
            self.pump = TerminalSessionPump(
                engine: engine, transport: transport, initialSize: size,
                callbacks: .init(
                    onState: { next in state.withLock { $0 = next } },
                    onOutput: { fed.withLock { $0 = ContinuousClock.now } }))
        }

        var screen: String {
            guard let state = try? self.engine.makeRenderState() else { return "" }
            state.update(honoringRenderHold: false)
            return state.rows().map(\.text).joined(separator: "\n")
        }

        /// Types one byte and waits until output was fed to the engine. Milliseconds.
        func echoLatency(_ byte: UInt8) async -> Double? {
            self.fed.withLock { $0 = nil }
            self.pump.wakeLatch.arm()
            let start = ContinuousClock.now
            self.pump.sendInput([byte])
            let deadline = start + .seconds(3)
            while ContinuousClock.now < deadline {
                if let at = self.fed.withLock({ $0 }) {
                    let (seconds, attoseconds) = (at - start).components
                    return Double(seconds) * 1000 + Double(attoseconds) / 1e15
                }
                try? await Task.sleep(for: .microseconds(200))
            }
            return nil
        }
    }

    static func summary(_ values: [Double]) -> (min: Double, median: Double, p95: Double, max: Double) {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return (0, 0, 0, 0) }
        func rank(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int((p * Double(sorted.count)).rounded(.up)) - 1)] }
        return (sorted[0], rank(0.5), rank(0.95), sorted[sorted.count - 1])
    }

    @Test func moshEchoThroughThePumpIsCloseToSSH() async throws {
        let tag = Mosh.tag()
        let size = TerminalSize(cols: 80, rows: 24)
        var connection = SSH.connection
        connection.authMethods = [.password(.fixed("tester"))]
        let settings = MoshSettings(serverCommand: try await Mosh.serverCommand(), udpPortRange: Mosh.forwardedPorts)
        // The tag only marks the server's command line, so that exactly it can be ended.
        let startup = SSHStartupCommand("exec bash -l # \(tag)")
        let moshTransport = MoshSessionTransport(
            legs: .live(
                connection: connection, server: MoshSessionPolicy.serverConfig(settings: settings, startup: startup),
                terminal: SSHTerminalConfig(cols: size.cols, rows: size.rows, startupCommand: startup),
                hostKeyVerifier: SSH.verifier()),
            resumesRemoteSession: false)
        let mosh = try Leg(transport: moshTransport, size: size)
        let ssh = try Leg(
            transport: SSHTransport(
                connection: connection, terminal: SSHTerminalConfig(cols: size.cols, rows: size.rows),
                hostKeyVerifier: SSH.verifier()),
            size: size)
        var results: [String: [Double]] = [:]
        var lost = 0
        do {
            mosh.pump.start()
            ssh.pump.start()
            try await eventually(timeout: .seconds(40)) {
                mosh.state.withLock { $0 } == .connected && ssh.state.withLock { $0 } == .connected
            }
            #expect(moshTransport.isRoaming, "over Mosh, not the SSH fallback")
            try await eventually(timeout: .seconds(15)) { mosh.screen.contains("$") && ssh.screen.contains("$") }
            for leg in [mosh, ssh] { leg.pump.sendInput(Array("cat >/dev/null\n".utf8)) }
            try await Task.sleep(for: .seconds(1))

            let letters = Array("abefgijknopqstuvwxyz".utf8)
            for (phase, pause, count) in [("300ms", 300, 16), ("80ms", 80, 40)] {
                for index in 0..<count {
                    // In turns, half a pause apart: each leg sees one key per pause.
                    for (name, leg) in [("Mosh", mosh), ("SSH", ssh)] {
                        if let latency = await leg.echoLatency(letters[index % letters.count]) {
                            results["\(phase) \(name)", default: []].append(latency)
                        } else {
                            lost += 1
                        }
                        try await Task.sleep(for: .milliseconds(pause / 2))
                    }
                }
                for leg in [mosh, ssh] { leg.pump.sendInput([0x0d]) }
                try await Task.sleep(for: .milliseconds(500))
            }
            // What was typed is on the screen (the echo was the keys, not something else).
            #expect(mosh.screen.contains("abefgijknopqstuv"))
        } catch {
            await mosh.pump.close()
            await ssh.pump.close()
            await Mosh.killServers(tag)
            throw error
        }
        await mosh.pump.close()
        await ssh.pump.close()
        await Mosh.killServers(tag)

        print("\n== Keystroke → engine latency through the session pump, loopback, milliseconds ==")
        print("phase transport    min    med    p95    max")
        for key in results.keys.sorted() {
            let s = Self.summary(results[key] ?? [])
            print(key.padding(toLength: 13, withPad: " ", startingAt: 0) + String(format: "%6.1f %6.1f %6.1f %6.1f", s.min, s.median, s.p95, s.max))
        }
        #expect(lost == 0)
        // Generous: other interop suites may shape the link at the same time. Without that
        // the difference is about 10 ms (the server's own collection interval).
        for phase in ["300ms", "80ms"] {
            let moshMedian = Self.summary(results["\(phase) Mosh"] ?? []).median
            let sshMedian = Self.summary(results["\(phase) SSH"] ?? []).median
            #expect(moshMedian <= sshMedian + 60, "\(phase): Mosh \(moshMedian) ms, SSH \(sshMedian) ms")
        }
    }
}
