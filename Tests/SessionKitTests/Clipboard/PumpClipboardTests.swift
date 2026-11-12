import Foundation
import TerminalCore
import Testing
import Transport

@testable import SessionKit

private let esc = "\u{1b}"

/// The pump's part of the clipboard rules: it reports OSC 52 writes and the bell, and it
/// never answers anything about the clipboard.
@Suite struct PumpClipboardTests {
    struct Fixture {
        let transport = FakeTransport()
        let engine: GhosttyTerminalEngine
        let pump: TerminalSessionPump
        let writes = Recorder<TerminalClipboardWrite>()
        let bells = Recorder<Bool>()

        init() throws {
            engine = try GhosttyTerminalEngine(cols: 80, rows: 24)
            let writes = self.writes
            let bells = self.bells
            pump = TerminalSessionPump(
                engine: engine, transport: transport, initialSize: TerminalSize(cols: 80, rows: 24),
                callbacks: .init(onBell: { bells.append(true) }, onClipboardWrite: { writes.append($0) }))
        }

        func connect() async throws {
            pump.start()
            let pump = self.pump
            try await eventually { pump.connectionState == .connected }
        }

        /// Feeds `text`, then a cursor position request, and waits for its answer: by then
        /// everything before it has been parsed and any reply would have been written.
        func feedAndSettle(_ text: String) async throws -> String {
            let before = transport.written.count
            transport.emit(text + "\(esc)[6n")
            let transport = self.transport
            try await eventually { transport.written.count > before }
            // Give a (wrong) second write the chance to show up.
            try await Task.sleep(for: .milliseconds(20))
            return String(decoding: transport.written.dropFirst(before), as: UTF8.self)
        }
    }

    @Test func reportsClipboardWritesAndWritesNothingBack() async throws {
        let f = try Fixture()
        try await f.connect()
        let reply = try await f.feedAndSettle("\(esc)]52;c;aGVsbG8gZnJvbSBvc2M1Mg==\u{07}")  // "hello from osc52"
        #expect(f.writes.values.map(\.text) == ["hello from osc52"])
        #expect(reply == "\(esc)[1;1R", "only the cursor report; OSC 52 has no reply")
    }

    /// Security rule (CLAUDE.md): OSC 52 read requests are never honoured. Whatever the
    /// program asks, in whatever form, the pump sends nothing to the transport and reports
    /// no clipboard event, even right after a write put text "on the clipboard".
    @Test func neverRepliesToClipboardReads() async throws {
        let f = try Fixture()
        try await f.connect()
        _ = try await f.feedAndSettle("\(esc)]52;c;c2VjcmV0\u{07}")  // "secret"
        #expect(f.writes.values.count == 1)

        var queries = ""
        for target in ["c", "p", "s", "", "cp", "c0"] {
            queries += "\(esc)]52;\(target);?\u{07}"
            queries += "\(esc)]52;\(target);?\(esc)\\"
        }
        let reply = try await f.feedAndSettle(queries)
        #expect(reply == "\(esc)[1;1R", "nothing but the cursor report was written")
        #expect(!reply.contains("]52"))
        #expect(!String(decoding: f.transport.written, as: UTF8.self).contains("c2VjcmV0"))
        #expect(f.writes.values.count == 1, "a read request is not a clipboard event")
    }

    /// Kitty clipboard reads (OSC 5522) get the library's refusal status; never data.
    @Test func kittyClipboardReadCarriesNoData() async throws {
        let f = try Fixture()
        try await f.connect()
        _ = try await f.feedAndSettle("\(esc)]52;c;c2VjcmV0\u{07}")
        let reply = try await f.feedAndSettle("\(esc)]5522;type=read;dGV4dC9wbGFpbg==\(esc)\\")
        #expect(!reply.contains("status=DATA"))
        #expect(!reply.contains("c2VjcmV0"))
        #expect(!reply.contains("secret"))
        #expect(f.writes.values.count == 1)
    }

    @Test func reportsTheBell() async throws {
        let f = try Fixture()
        try await f.connect()
        _ = try await f.feedAndSettle("ding\u{07}")
        #expect(f.bells.values.count == 1)
        #expect(f.writes.values.isEmpty)
    }

    @Test func probeUsesTheTransport() async throws {
        let f = try Fixture()
        #expect(await f.pump.probeLiveness(timeout: .seconds(1)) == false, "not connected")
        try await f.connect()
        #expect(await f.pump.probeLiveness(timeout: .seconds(1)) == true)
        f.transport.setAnswersProbes(false)
        #expect(await f.pump.probeLiveness(timeout: .seconds(1)) == false)
        #expect(f.transport.probeCalls == 2)
    }
}
