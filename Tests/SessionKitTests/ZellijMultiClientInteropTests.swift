import Foundation
import TerminalCore
import Testing
import Transport

@testable import SessionKit

/// A Zellij session shared with other clients, through the app's stack
/// (`SSHTransport` → `TerminalSessionPump` → `GhosttyTerminalEngine`).
///
/// Zellij sizes a session to its smallest client and draws only that area.
/// Whatever the other clients and our own grid do (attach, leave, a pinch
/// through several widths, the keyboard), our screen must equal what a client
/// attaching afresh at our size gets, and nothing may be left outside the
/// session's area.
///
/// Runs only with `MOSHAMMER_INTEROP=1` and the server from `docker/` up.
@Suite(
    .enabled(if: ProcessInfo.processInfo.environment["MOSHAMMER_INTEROP"] == "1"), .serialized,
    .timeLimit(.minutes(5)))
struct ZellijMultiClientInteropTests {
    typealias Probe = CursorProbeInteropTests

    /// One attached client: the app's stack plus a model of the renderer's
    /// row cache (rows are replaced only when the render state reports them
    /// dirty, as `CoreTextRenderer` does).
    final class Client {
        let engine: GhosttyTerminalEngine
        let tap: TapTransport
        let pump: TerminalSessionPump
        let state: any TerminalRenderState
        var cached: [String] = []
        let knownHosts: URL

        init(command: String, size: TerminalSize) throws {
            engine = try GhosttyTerminalEngine(cols: size.cols, rows: size.rows)
            knownHosts = FileManager.default.temporaryDirectory
                .appending(path: "moshammer-mc-\(UUID().uuidString)").appending(path: "known_hosts.json")
            tap = TapTransport(
                SSHTransport(
                    connection: Probe.connection,
                    terminal: SSHTerminalConfig(
                        cols: size.cols, rows: size.rows, startupCommand: SSHStartupCommand(command)),
                    hostKeyVerifier: Probe.verifier(knownHosts)))
            pump = TerminalSessionPump(engine: engine, transport: tap, initialSize: size)
            state = try engine.makeRenderState()
        }

        func connect() async throws {
            pump.start()
            let pump = self.pump
            try await eventually(timeout: .seconds(30)) {
                pump.connectionState == .connected || pump.connectionState.isTerminal
            }
        }

        /// One renderer frame.
        func frame() {
            guard state.update() == .updated else { return }
            if state.dirty == .none { return }
            let size = state.size
            if cached.count != size.rows || state.dirty == .full {
                cached = state.rows().map(\.text)
            } else {
                state.forEachRow(dirtyOnly: true) { cached[$0.y] = $0.text }
            }
            state.markClean()
        }

        func settle(_ ms: Int = 1500) async throws {
            for _ in 0..<(ms / 16) {
                try await Task.sleep(for: .milliseconds(16))
                frame()
            }
        }

        /// The engine's screen read afresh, not through the incremental cache.
        func fresh() throws -> [String] {
            let state = try engine.makeRenderState()
            state.update(honoringRenderHold: false)
            return state.rows().map(\.text)
        }

        func close() async {
            await pump.close()
            try? FileManager.default.removeItem(at: knownHosts.deletingLastPathComponent())
        }
    }

    @Test func screenMatchesAFreshClientThroughResizesAndOtherClients() async throws {
        let name = "mc-\(UInt32.random(in: 0..<UInt32.max))"
        var clients: [Client] = []
        func attach(_ cols: Int, _ rows: Int, create: Bool = false) async throws -> Client {
            let client = try Client(
                command: "zellij attach \(create ? "-c " : "")\(name)", size: TerminalSize(cols: cols, rows: rows))
            clients.append(client)
            try await client.connect()
            #expect(client.pump.connectionState == .connected)
            return client
        }
        do {
            // A small client owns the session first, as in the report.
            let small = try await attach(62, 26, create: true)
            try await small.settle(3000)
            small.pump.sendInput([0x1B])  // Zellij's first-run tip.
            try await small.settle(500)
            let fill =
                #"clear; for i in $(seq 1 30); do printf '  - item %02d %s\n' $i "#
                + #""$(head -c $((40 + i * 2)) /dev/zero | tr '\0' 'x')"; done"#
            small.pump.sendInput(Array(fill.utf8) + [0x0D])
            try await small.settle(1500)

            let phone = try await attach(84, 37)
            func resize(_ cols: Int, _ rows: Int, wait: Int) async throws {
                phone.pump.resize(cols: cols, rows: rows, cellWidthPx: 11, cellHeightPx: 24)
                if wait > 0 { try await phone.settle(wait) }
            }
            /// `session`: the area Zellij draws (the smallest client).
            func check(_ label: Comment, session: TerminalSize) async throws {
                let mine = try phone.fresh()
                #expect(phone.cached == mine, "the renderer's row cache is stale: \(label)")
                for (y, row) in mine.enumerated() {
                    let outside = y >= session.rows ? Substring(row) : row.dropFirst(session.cols)
                    #expect(outside.allSatisfy { $0 == " " }, "row \(y) has text outside the session: \(label)")
                }
                let witness = try await attach(phone.engine.size.cols, phone.engine.size.rows)
                try await witness.settle(1800)
                let truth = try witness.fresh()
                await witness.close()
                try await phone.settle(700)
                // Row 0 is the tab bar: it counts the attached clients, the witness included.
                #expect(Array(mine.dropFirst()) == Array(truth.dropFirst()), label)
            }

            try await resize(84, 37, wait: 2500)
            try await check("attached while a 62x26 client constrains", session: TerminalSize(cols: 62, rows: 26))

            let medium = try await attach(78, 62)
            let wide = try await attach(161, 35)
            await small.close()
            try await phone.settle(2500)
            try await check("the small client left", session: TerminalSize(cols: 78, rows: 35))

            // Above the session's size: Zellij has nothing to redraw.
            for (cols, rows) in [(80, 35), (90, 40), (84, 37)] { try await resize(cols, rows, wait: 1200) }
            try await check("resized above the session's size", session: TerminalSize(cols: 78, rows: 35))

            // A pinch: narrower step by step, and back.
            for (cols, rows) in [(80, 35), (76, 33), (70, 30), (62, 27), (70, 30), (76, 33), (80, 35), (84, 37)] {
                try await resize(cols, rows, wait: 120)
            }
            try await phone.settle(2000)
            try await check("after a pinch", session: TerminalSize(cols: 78, rows: 35))

            try await resize(84, 22, wait: 1500)
            try await check("keyboard shown", session: TerminalSize(cols: 78, rows: 22))
            try await resize(84, 37, wait: 1500)

            // In quick succession. `MOSHAMMER_STORMS` repeats it, to hunt a timing.
            let storms = Int(ProcessInfo.processInfo.environment["MOSHAMMER_STORMS"] ?? "") ?? 1
            for _ in 0..<storms {
                var waits: [Int] = []
                let traced = phone.tap.trace.values.count
                for (cols, rows) in [(80, 35), (70, 30), (62, 28), (84, 37), (84, 22), (84, 30), (84, 37)] {
                    waits.append(Int.random(in: 0...100))
                    try await resize(cols, rows, wait: waits.last!)
                }
                try await phone.settle(2500)
                let trace = phone.tap.trace.values.dropFirst(traced).joined(separator: "; ")
                try await check(
                    "after a storm of resizes, \(waits) ms apart; ms, sizes sent, bytes received: \(trace)",
                    session: TerminalSize(cols: 78, rows: 35))
            }

            await medium.close()
            await wide.close()
            try await phone.settle(2500)
            try await check("alone", session: TerminalSize(cols: 84, rows: 37))
        } catch {
            for client in clients { await client.close() }
            await Probe.removeZellijSession(name)
            throw error
        }
        for client in clients { await client.close() }
        await Probe.removeZellijSession(name)
    }
}
