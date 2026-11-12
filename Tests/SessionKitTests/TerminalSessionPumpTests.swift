import Foundation
import TerminalCore
import Testing
import Transport

@testable import SessionKit

private let esc = "\u{1b}"

@Suite struct TerminalSessionPumpTests {
    @Test func publishesTransportStatesInOrder() async throws {
        let h = try Harness()
        try await h.connect()
        let states = h.states
        try await eventually { states.values.count == 3 }
        #expect(states.values == [.connecting, .authenticating, .connected])

        h.transport.drop(.remoteClosed(exitStatus: 0))
        try await eventually { states.values.count == 4 }
        #expect(states.values.last == .disconnected(.remoteClosed(exitStatus: 0)))
        #expect(h.pump.connectionState.isTerminal)
    }

    @Test func startIsIdempotent() async throws {
        let h = try Harness()
        h.pump.start()
        h.pump.start()
        try await h.connect()
        #expect(h.transport.connectCalls == 1)
    }

    @Test func failedConnectIsPublished() async throws {
        let h = try Harness(transport: FakeTransport(failure: .connectionRefused))
        h.pump.start()
        let states = h.states
        try await eventually { states.values.last == .failed(.connectionRefused) }
        #expect(h.pump.connectionState.bannerText == TransportError.connectionRefused.userMessage)
    }

    @Test func feedsOutputToTheEngine() async throws {
        let h = try Harness()
        try await h.connect()
        h.transport.emit("hello ")
        h.transport.emit("wörld")
        let counters = h.pump.counters
        try await eventually { counters.snapshot.chunksReceived == 2 }
        #expect(try h.rowText(0) == "hello wörld")
        #expect(counters.snapshot.bytesReceived == UInt64("hello wörld".utf8.count))
    }

    @Test func writesEngineRepliesToTheTransport() async throws {
        let h = try Harness()
        try await h.connect()
        h.transport.emit("ab\(esc)[6n")  // cursor position report
        let transport = h.transport
        try await eventually { !transport.written.isEmpty }
        #expect(String(decoding: transport.written, as: UTF8.self) == "\(esc)[1;3R")
        #expect(h.pump.counters.snapshot.bytesSent == 6)
    }

    @Test func keepsWriteOrder() async throws {
        let h = try Harness(transport: FakeTransport(writeDelay: .microseconds(200)))
        try await h.connect()
        var expected: [UInt8] = []
        for index in 0..<300 {
            let bytes = Array("<\(index)>".utf8)
            expected += bytes
            if index % 3 == 0 {
                h.pump.perform([.send(bytes)])
            } else {
                h.pump.sendInput(bytes)
            }
        }
        let transport = h.transport
        let count = expected.count
        try await eventually(timeout: .seconds(20)) { transport.written.count == count }
        #expect(transport.written == expected)
    }

    @Test func dropsUserInputBeforeConnectButKeepsEngineReplies() async throws {
        let h = try Harness(transport: FakeTransport(holdConnect: true))
        h.pump.start()
        let pump = h.pump
        try await eventually { pump.connectionState == .connecting }
        h.pump.sendInput(Array("typed too early".utf8))
        // A reply produced before the transport is connected.
        h.engine.feed("\(esc)[6n")
        h.transport.finishConnect()
        try await eventually { pump.connectionState == .connected }
        h.pump.sendInput(Array("x".utf8))
        let transport = h.transport
        try await eventually { transport.written.last == UInt8(ascii: "x") }
        #expect(String(decoding: transport.written, as: UTF8.self) == "\(esc)[1;1Rx")
    }

    @Test func dropsInputAfterDisconnect() async throws {
        let h = try Harness()
        try await h.connect()
        await h.pump.close()
        let pump = h.pump
        try await eventually { pump.connectionState == .disconnected(.closedByUser) }
        h.pump.sendInput([0x61])
        h.pump.resize(cols: 100, rows: 30, cellWidthPx: 8, cellHeightPx: 16)
        try await Task.sleep(for: .milliseconds(30))
        #expect(h.transport.log.isEmpty)
    }

    @Test func resizesEngineAndTransport() async throws {
        let h = try Harness()
        try await h.connect()
        #expect(h.pump.resize(cols: 100, rows: 30, cellWidthPx: 8, cellHeightPx: 16))
        #expect(h.engine.size == TerminalSize(cols: 100, rows: 30))
        let transport = h.transport
        try await eventually { transport.resizes == [.resize(cols: 100, rows: 30)] }

        // The same size again is not sent twice.
        h.pump.resize(cols: 100, rows: 30, cellWidthPx: 8, cellHeightPx: 16)
        h.pump.sendInput([0x61])
        try await eventually { transport.written == [0x61] }
        #expect(transport.resizes.count == 1)
    }

    /// The keyboard flicks up and down, or a pinch ends where it began: the engine was
    /// resized there and back. The remote program must be made to repaint even though the
    /// final size is the one it already has.
    @Test func returningToTheSentSizeByWayOfUnsentSizesForcesARepaint() async throws {
        let h = try Harness()
        try await h.connect()
        h.pump.resize(cols: 100, rows: 30, cellWidthPx: 8, cellHeightPx: 16)
        let transport = h.transport
        try await eventually { transport.resizes == [.resize(cols: 100, rows: 30)] }

        h.pump.resize(cols: 100, rows: 18, cellWidthPx: 8, cellHeightPx: 16)
        h.pump.resize(cols: 100, rows: 30, cellWidthPx: 8, cellHeightPx: 16)
        h.pump.sendInput([0x61])
        try await eventually { transport.written == [0x61] }
        // The remote side is shown the detour, whether the writer caught the 18-row size in
        // between or not, and the two sizes are far enough apart to be seen as two.
        try await eventually { transport.resizes.count == 3 }
        #expect(Array(transport.resizes.dropFirst()) == [.resize(cols: 100, rows: 18), .resize(cols: 100, rows: 30)])
        #expect(h.engine.size == TerminalSize(cols: 100, rows: 30))
    }

    /// Sizes that follow each other at once are not sent at once: a remote program that
    /// gets them within milliseconds may only look at the last.
    @Test func sizesGoOutApart() async throws {
        let h = try Harness()
        try await h.connect()
        let transport = h.transport
        let start = ContinuousClock.now
        h.pump.resize(cols: 100, rows: 30, cellWidthPx: 8, cellHeightPx: 16)
        try await eventually { transport.resizes.count == 1 }
        h.pump.resize(cols: 100, rows: 18, cellWidthPx: 8, cellHeightPx: 16)
        try await eventually { transport.resizes.count == 2 }
        #expect(ContinuousClock.now - start >= TerminalSessionPump.resizeSpacing)
        // During the wait only the latest counts.
        h.pump.resize(cols: 90, rows: 20, cellWidthPx: 8, cellHeightPx: 16)
        h.pump.resize(cols: 80, rows: 24, cellWidthPx: 8, cellHeightPx: 16)
        try await eventually { transport.resizes.last == .resize(cols: 80, rows: 24) }
        #expect(transport.resizes.count <= 4, "at most one of the two went out in between")
        #expect(ContinuousClock.now - start >= TerminalSessionPump.resizeSpacing * 2)
    }

    @Test func rejectsInvalidSize() async throws {
        let h = try Harness()
        try await h.connect()
        #expect(!h.pump.resize(cols: 0, rows: 0, cellWidthPx: 8, cellHeightPx: 16))
        #expect(h.engine.size == TerminalSize(cols: 80, rows: 24))
    }

    @Test func sendsSizeChangedDuringConnectFirst() async throws {
        let h = try Harness(transport: FakeTransport(holdConnect: true))
        h.pump.start()
        let pump = h.pump
        try await eventually { pump.connectionState == .connecting }
        h.pump.resize(cols: 50, rows: 20, cellWidthPx: 8, cellHeightPx: 16)
        h.pump.resize(cols: 60, rows: 40, cellWidthPx: 8, cellHeightPx: 16)
        h.engine.feed("\(esc)[6n")
        h.transport.finishConnect()
        let transport = h.transport
        try await eventually { transport.log.count == 2 }
        // Only the latest size, and before any bytes.
        #expect(transport.log == [.resize(cols: 60, rows: 40), .write(Array("\(esc)[1;1R".utf8))])
    }

    @Test func resizeKeepsItsPlaceInTheWriteOrder() async throws {
        let h = try Harness(transport: FakeTransport(writeDelay: .milliseconds(1)))
        try await h.connect()
        h.pump.sendInput([0x61])
        h.pump.resize(cols: 90, rows: 20, cellWidthPx: 8, cellHeightPx: 16)
        h.pump.sendInput([0x62])
        let transport = h.transport
        try await eventually { transport.log.count == 3 }
        #expect(transport.log == [.write([0x61]), .resize(cols: 90, rows: 20), .write([0x62])])
    }

    @Test func reportsTitleAndIgnoresBellAndClipboard() async throws {
        let h = try Harness()
        try await h.connect()
        // Title, bell, and an OSC 52 clipboard write ("hi").
        h.transport.emit("\(esc)]2;my title\u{07}\u{07}\(esc)]52;c;aGk=\u{07}done")
        let titles = h.titles
        try await eventually { titles.values == ["my title"] }
        let counters = h.pump.counters
        try await eventually { counters.snapshot.chunksReceived == 1 }
        #expect(try h.rowText(0) == "done")
        #expect(h.transport.log.isEmpty)
    }

    @Test func performHandlesSendDelayAndScrollAndReturnsTheRest() async throws {
        let h = try Harness(cols: 20, rows: 4)
        try await h.connect()
        h.transport.emit((1...20).map { "line\($0)" }.joined(separator: "\r\n"))
        let counters = h.pump.counters
        try await eventually { counters.snapshot.chunksReceived == 1 }
        #expect(h.engine.scrollbar.isAtBottom)

        let state = StickyModifierState(ctrl: .armed)
        let unhandled = h.pump.perform([
            .scrollViewport(rows: -3),
            .modifierStateChanged(state),
            .requestPaste,
            .wheelUnavailable,
        ])
        #expect(unhandled == [.modifierStateChanged(state), .requestPaste, .wheelUnavailable])
        #expect(!h.engine.scrollbar.isAtBottom)

        // Input returns to the live screen; the delay keeps its place.
        let start = ContinuousClock.now
        h.pump.perform([.send([0x61]), .delay(.milliseconds(60)), .send([0x62])])
        #expect(h.engine.scrollbar.isAtBottom)
        let transport = h.transport
        try await eventually { transport.written == [0x61, 0x62] }
        #expect(ContinuousClock.now - start >= .milliseconds(60))
    }

    @Test func wakesOnlyWhenArmed() async throws {
        let h = try Harness()
        try await h.connect()
        let counters = h.pump.counters
        h.transport.emit("a")
        try await eventually { counters.snapshot.chunksReceived == 1 }
        #expect(h.wakes.values.isEmpty)

        h.pump.wakeLatch.arm()
        h.transport.emit("b")
        h.transport.emit("c")
        try await eventually { counters.snapshot.chunksReceived == 3 }
        #expect(h.wakes.values.count == 1)
    }

    @Test func connectionStateTexts() {
        #expect(ConnectionState(.connected).bannerText == nil)
        #expect(ConnectionState(.connecting).bannerText == "Connecting…")
        #expect(ConnectionState(.authenticating).bannerText == "Authenticating…")
        #expect(ConnectionState(.disconnected(.keepaliveTimeout)).isTerminal)
        #expect(!ConnectionState(.idle).isTerminal)

        let key = SSHHostKey(keyType: "ssh-ed25519", blob: Data([1, 2, 3]))
        let mismatch = HostKeyMismatch(host: "h", port: 22, presented: key, knownFingerprints: ["SHA256:x"])
        #expect(ConnectionState(.failed(.hostKeyMismatch(mismatch))).hostKeyMismatch == mismatch)
        #expect(ConnectionState(.failed(.authenticationFailed)).hostKeyMismatch == nil)
    }
}
