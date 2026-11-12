import Foundation
import TerminalCore
import Testing
import Transport

@testable import SessionKit

/// Forwards to another transport and records every output chunk and write,
/// so a failing probe can show exactly what the remote side sent.
final class TapTransport: TerminalTransport {
    let inner: any TerminalTransport
    let output: AsyncStream<Data>
    var state: AsyncStream<TransportState> { inner.state }
    let chunks = Recorder<[UInt8]>()
    let writes = Recorder<[UInt8]>()
    /// Sizes sent and chunk sizes received, with the time: for a failing test's message.
    /// No content.
    let trace = Recorder<String>()
    private static let origin = ContinuousClock.now
    private static func stamp() -> String {
        let elapsed = ContinuousClock.now - origin
        return "\(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)"
    }

    init(_ inner: any TerminalTransport) {
        self.inner = inner
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        output = stream
        let source = inner.output
        let chunks = self.chunks
        let trace = self.trace
        Task.detached {
            for await chunk in source {
                trace.append("\(Self.stamp()) in \(chunk.count)")
                chunks.append(Array(chunk))
                continuation.yield(chunk)
            }
            continuation.finish()
        }
    }

    func connect() async throws { try await inner.connect() }
    func write(_ data: Data) async throws {
        writes.append(Array(data))
        try await inner.write(data)
    }
    func resize(cols: Int, rows: Int) async throws {
        trace.append("\(Self.stamp()) send \(cols)x\(rows)")
        try await inner.resize(cols: cols, rows: rows)
        trace.append("\(Self.stamp()) sent \(cols)x\(rows)")
    }
    func close() async { await inner.close() }

    /// Bytes with escapes spelled out (`\e`, `\r`, `\x9c`).
    static func printable(_ bytes: [UInt8]) -> String {
        var out = ""
        for byte in bytes {
            switch byte {
            case 0x1B: out += "\\e"
            case 0x0D: out += "\\r"
            case 0x0A: out += "\\n"
            case 0x20...0x7E: out.append(Character(Unicode.Scalar(byte)))
            default: out += String(format: "\\x%02x", byte)
            }
        }
        return out
    }
}

/// Where the cursor ends up while typing, through the app's real stack:
/// `SSHTransport` → `TerminalSessionPump` → `GhosttyTerminalEngine` → a render
/// state driven like `CoreTextRenderer.render` drives it (update, the idle
/// check, dirty rows, cursor, `markClean`, at 60 Hz, honouring render holds).
///
/// After every typed character the cursor the renderer would have drawn last
/// must sit in the cell right after the typed text, without any further
/// output or input ("at rest").
///
/// Runs only with `MOSHAMMER_INTEROP=1` and the server from `docker/` up.
/// Set `MOSHAMMER_CURSOR_PROBE_LOG=1` to print the chunks around each key.
@Suite(
    .enabled(if: ProcessInfo.processInfo.environment["MOSHAMMER_INTEROP"] == "1"), .serialized,
    .timeLimit(.minutes(3)))
struct CursorProbeInteropTests {
    static let log = ProcessInfo.processInfo.environment["MOSHAMMER_CURSOR_PROBE_LOG"] == "1"
    static let port = Int(ProcessInfo.processInfo.environment["MOSHAMMER_SSH_PORT"] ?? "") ?? 2222

    static var connection: SSHConnectionConfig {
        SSHConnectionConfig(
            host: "127.0.0.1", port: port, user: "tester", authMethods: [.password(.fixed("tester"))],
            connectTimeout: .seconds(10), authenticationTimeout: .seconds(20))
    }

    static func verifier(_ knownHosts: URL) -> TrustOnFirstUseVerifier {
        TrustOnFirstUseVerifier(store: FileKnownHostsStore(fileURL: knownHosts)) { _ in true }
    }

    /// The renderer's per-frame decisions, without the drawing.
    struct FrameLoop {
        let state: any TerminalRenderState
        /// The cursor as last "drawn".
        var shown: TerminalCursor?
        var heldFrames = 0

        mutating func frame() {
            guard state.update() == .updated else {
                heldFrames += 1
                return
            }
            let cursor = state.cursor
            if state.dirty == .none, cursor == shown { return }
            var cursorRowTouched = state.dirty == .full
            state.forEachRow(dirtyOnly: state.dirty != .full) { row in
                if row.y == cursor.position?.row { cursorRowTouched = true }
            }
            if cursorRowTouched || cursor != shown { shown = cursor }
            state.markClean()
        }
    }

    private func probe(command: String?, dismissTip: Bool) async throws {
        let size = TerminalSize(cols: 60, rows: 30)
        let engine = try GhosttyTerminalEngine(cols: size.cols, rows: size.rows)
        let knownHosts = FileManager.default.temporaryDirectory
            .appending(path: "moshammer-probe-\(UUID().uuidString)").appending(path: "known_hosts.json")
        defer { try? FileManager.default.removeItem(at: knownHosts.deletingLastPathComponent()) }
        let tap = TapTransport(
            SSHTransport(
                connection: Self.connection,
                terminal: SSHTerminalConfig(
                    cols: size.cols, rows: size.rows, startupCommand: command.map { SSHStartupCommand($0) }),
                hostKeyVerifier: Self.verifier(knownHosts)))
        let pump = TerminalSessionPump(engine: engine, transport: tap, initialSize: size)
        pump.start()
        try await eventually(timeout: .seconds(30)) {
            pump.connectionState == .connected || pump.connectionState.isTerminal
        }
        #expect(pump.connectionState == .connected)
        // As the view does once it knows its grid and cell size.
        pump.resize(cols: size.cols, rows: size.rows, cellWidthPx: 20, cellHeightPx: 45)

        var loop = FrameLoop(state: try engine.makeRenderState())
        func frames(_ count: Int) async throws {
            for _ in 0..<count {
                try await Task.sleep(for: .milliseconds(16))
                loop.frame()
            }
        }
        func rows() -> [String] { loop.state.rows().map(\.text) }

        // The shell prompt, then quiet.
        let deadline = ContinuousClock.now + .seconds(20)
        while !rows().contains(where: { $0.contains("$") }), ContinuousClock.now < deadline { try await frames(1) }
        try await frames(90)

        var input = InputController(encoder: engine)
        if dismissTip {
            // Zellij's first-run tip pane takes the focus.
            pump.perform(input.perform(.key(KeyEvent(.escape)), at: 0))
            try await frames(60)
        }
        if Self.log {
            for bytes in tap.writes.values { print("tx \(TapTransport.printable(bytes))") }
        }

        var typed = ""
        for character in ["q", "j", "z", "k"] {
            let before = tap.chunks.values.count
            typed += character
            pump.perform(input.insertText(character))
            try await frames(45)
            if Self.log {
                for bytes in tap.chunks.values[before...] { print("rx \(TapTransport.printable(bytes))") }
            }

            let screen = rows()
            guard let y = screen.firstIndex(where: { $0.contains("$ " + typed) }),
                let range = screen[y].range(of: "$ " + typed)
            else {
                Issue.record("the typed text is not on the screen")
                continue
            }
            let end = screen[y].distance(from: screen[y].startIndex, to: range.upperBound)
            let expected = TerminalPosition(column: end, row: y)
            #expect(loop.shown?.position == expected, "after typing \(typed)")
            #expect(loop.shown?.isVisible == true)
            #expect(loop.shown?.isOnWideTail == false)
            #expect(engine.cursorPosition == expected)
            #expect(!engine.isRenderHeld)
        }

        pump.sendInput([0x15])  // Ctrl-U: leave no half-typed line behind.
        try await frames(10)
        await pump.close()
    }

    @Test func cursorFollowsTypingInAPlainShell() async throws {
        try await probe(command: nil, dismissTip: false)
    }

    @Test func cursorFollowsTypingInsideZellij() async throws {
        let name = "cursor-probe-\(UInt32.random(in: 0..<UInt32.max))"
        do {
            try await probe(command: "zellij attach -c \(name)", dismissTip: true)
        } catch {
            await Self.removeZellijSession(name)
            throw error
        }
        await Self.removeZellijSession(name)
    }

    /// Only this test's session: other users of the test server keep theirs.
    static func removeZellijSession(_ name: String) async {
        let knownHosts = FileManager.default.temporaryDirectory
            .appending(path: "moshammer-probe-\(UUID().uuidString)").appending(path: "known_hosts.json")
        defer { try? FileManager.default.removeItem(at: knownHosts.deletingLastPathComponent()) }
        _ = try? await SSHExec.run(
            "zellij kill-session \(name); zellij delete-session --force \(name); true",
            config: connection, hostKeyVerifier: verifier(knownHosts))
    }
}
