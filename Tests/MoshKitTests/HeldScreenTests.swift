import Foundation
import Testing

@testable import MoshKit

/// A scripted server whose states are real screens: a frame from state A to state B carries
/// the terminal bytes that turn screen A into screen B, as stock mosh-server's do.
struct ScreenServer {
    var screens: [UInt64: HostScreen] = [0: HostScreen(cols: 80, rows: 24)]
    var newest: UInt64 = 0

    /// The remote program printed something: a new state.
    @discardableResult
    mutating func produce(_ text: String) -> UInt64 {
        var screen = self.screens[self.newest]!
        screen.feed(Array(text.utf8))
        self.newest += 1
        self.screens[self.newest] = screen
        return self.newest
    }

    /// The terminal got a new size: a new state with a repaint.
    @discardableResult
    mutating func resize(cols: Int, rows: Int, text: String) -> UInt64 {
        var screen = self.screens[self.newest]!.resized(cols: cols, rows: rows)
        screen.feed(Array(text.utf8))
        self.newest += 1
        self.screens[self.newest] = screen
        return self.newest
    }

    func instruction(
        from base: UInt64, to state: UInt64? = nil, throwaway: UInt64? = nil, echoAck: UInt64? = nil
    ) -> TransportInstruction {
        let state = state ?? self.newest
        let old = self.screens[base]!
        let new = self.screens[state]!
        var instruction = TransportInstruction()
        instruction.oldNumber = base
        instruction.newNumber = state
        instruction.throwawayNumber = throwaway ?? base
        var operations: [HostOperation] = []
        if old.cols != new.cols || old.rows != new.rows { operations.append(.resize(cols: new.cols, rows: new.rows)) }
        let bytes = HostScreenDiff.bytes(from: old, to: new)
        if !bytes.isEmpty { operations.append(.hostBytes(bytes)) }
        if let echoAck { operations.append(.echoAck(echoAck)) }
        instruction.diff = HostMessage(operations: operations).encoded()
        return instruction
    }
}

extension Pair {
    mutating func deliver(_ instruction: TransportInstruction) {
        self.deliver(self.server.datagrams(for: instruction))
    }

    /// What a terminal that got all host bytes so far shows.
    func display(cols: Int = 80, rows: Int = 24) -> HostScreen {
        var screen = HostScreen(cols: cols, rows: rows)
        screen.feed(self.hostBytes)
        return screen
    }
}

/// The receiver with copies of recent host states (ADR 0019, rules S-17 to S-19).
@Suite struct HeldScreenTests {
    func connected(config: MoshCore.Config = .forTests) throws -> (Pair, ScreenServer) {
        var pair = try Pair(config: config)
        pair.connect()
        return (pair, ScreenServer())
    }

    /// Continuous output over a link whose round trip is longer than the frame interval:
    /// every frame is built on a state two frames back. All of them are shown.
    @Test func everyFrameIsShownWhileTheServersBaseLagsBehind() throws {
        var (pair, server) = try self.connected()
        server.produce("\u{1b}[H\u{1b}[2Jtop - 10:00\r\nrow a\r\nrow b")
        pair.deliver(server.instruction(from: 0))
        server.produce("\u{1b}[1;7H10:01\u{1b}[2;1Hrow c")
        pair.deliver(server.instruction(from: 0))
        for step in 3...30 {
            server.produce("\u{1b}[1;7H10:\(step)\u{1b}[\(2 + step % 3);1Hrow \(step) \u{1b}[0;3\(step % 8)mcolour\u{1b}[0m\u{1b}[K")
            let base = UInt64(step - 3)
            let before = pair.hostBytes.count
            pair.deliver(server.instruction(from: base))
            #expect(pair.client.hostState == UInt64(step))
            #expect(pair.hostBytes.count > before, "state \(step) was not shown")
            #expect(pair.display().canonical == server.screens[UInt64(step)]!.canonical, "state \(step)")
            #expect(pair.client.confirmedScreen?.canonical == server.screens[UInt64(step)]!.canonical)
            // Acknowledged at once, like every applied state.
            #expect(pair.flushToServer().last?.ackNumber == UInt64(step))
        }
        #expect(pair.client.statistics.hostDiffsWithUnknownBase == 0)
        #expect(pair.client.statistics.hostDiffsRepainted == 0)
        #expect(pair.client.statistics.hostDiffsRebased == 29)
        #expect(pair.client.statistics.hostStatesApplied == 30)
        #expect(pair.client.statistics.maxBaseLag == 2)
        // The server said which states it can still build on: the others are gone.
        #expect(pair.client.heldScreenCount == 4)
    }

    /// The receiver without the model drops every one of those frames but the first.
    @Test func withoutTheModelThoseFramesAreDropped() throws {
        var (pair, server) = try self.connected(config: .withoutScreenModel)
        server.produce("one")
        pair.deliver(server.instruction(from: 0))
        server.produce("\u{1b}[1;1HTWO")
        pair.deliver(server.instruction(from: 0))
        #expect(pair.client.hostState == 1)
        #expect(pair.client.statistics.hostDiffsWithUnknownBase == 1)
        #expect(pair.client.heldScreenCount == 0)
        #expect(pair.client.confirmedScreen == nil)
    }

    @Test func aDiffWhoseBaseIsNotHeldIsDroppedAndTheAcknowledgedStateStays() throws {
        var (pair, server) = try self.connected()
        server.produce("one")
        pair.deliver(server.instruction(from: 0))
        server.produce("\u{1b}[2;1Htwo")  // state 2: lost on the way
        server.produce("\u{1b}[3;1Hthree")
        // Built on the lost state (the server assumed it had arrived, rule S-18).
        let shown = pair.hostBytes
        pair.deliver(server.instruction(from: 2, throwaway: 1))
        #expect(pair.client.hostState == 1)
        #expect(pair.hostBytes == shown)
        #expect(pair.client.statistics.hostDiffsWithUnknownBase == 1)
        pair.now += 25
        #expect(pair.flushToServer().last?.ackNumber == 1)
        // The server falls back to what we acknowledged.
        pair.deliver(server.instruction(from: 1))
        #expect(pair.client.hostState == 3)
        #expect(pair.display().canonical == server.screens[3]!.canonical)
        // A late copy of the lost state, and a duplicate, change nothing.
        let before = pair.hostBytes
        pair.deliver(server.instruction(from: 1, to: 2))
        pair.deliver(server.instruction(from: 1))
        #expect(pair.hostBytes == before)
        #expect(pair.client.hostState == 3)
    }

    /// Out of order: a newer frame first, then an older one from the same base.
    @Test func anOlderStateThatArrivesLateIsIgnored() throws {
        var (pair, server) = try self.connected()
        server.produce("a")
        server.produce("\u{1b}[2;1Hb")
        server.produce("\u{1b}[3;1Hc")
        pair.deliver(server.instruction(from: 0, to: 3))
        pair.deliver(server.instruction(from: 0, to: 2))
        pair.deliver(server.instruction(from: 0, to: 1))
        #expect(pair.client.hostState == 3)
        #expect(pair.client.statistics.hostStatesApplied == 1)
        #expect(pair.display().canonical == server.screens[3]!.canonical)
    }

    /// Bell, clipboard and title reach the terminal once, although every frame that is
    /// built on a state before them carries them again.
    @Test func eventsReachTheTerminalOnce() throws {
        var (pair, server) = try self.connected()
        server.produce("start")
        pair.deliver(server.instruction(from: 0))
        server.produce("\u{7}\u{1b}]52;c;aGVsbG8=\u{7}\u{1b}]2;new title\u{7}\u{1b}[2;1Hrang")
        server.produce("\u{1b}[3;1Hmore")
        server.produce("\u{1b}[4;1Heven more")
        // Three frames on the same base, each with the bell and the clipboard in it.
        for state in 2...4 {
            let instruction = server.instruction(from: 1, to: UInt64(state))
            let diff = try HostMessage(decoding: instruction.diff)
            guard case .hostBytes(let bytes)? = diff.operations.first else {
                Issue.record("no host bytes")
                return
            }
            #expect(bytes.first == 0x07)
            pair.deliver(instruction)
        }
        #expect(pair.client.hostState == 4)
        let text = pair.text
        #expect(text.components(separatedBy: "\u{1b}]52;").count == 2, "the clipboard request must arrive once")
        #expect(text.components(separatedBy: "\u{1b}]2;new title").count == 2)
        // One bell, plus the terminators of the two commands.
        #expect(pair.hostBytes.filter { $0 == 0x07 }.count == 3)
        #expect(pair.display().canonical == server.screens[4]!.canonical)
        // A later bell rings again.
        server.produce("\u{7}")
        pair.deliver(server.instruction(from: 2, throwaway: 2))
        #expect(pair.hostBytes.filter { $0 == 0x07 }.count == 4)
    }

    @Test func heldStatesAreBoundedAndReleasedWhenTheServerMovesOn() throws {
        var (pair, server) = try self.connected()
        // The server never hears an acknowledgement: everything is built on state 0.
        for step in 1...40 {
            server.produce("\u{1b}[1;1Hstep \(step)")
            pair.deliver(server.instruction(from: 0, throwaway: 0))
        }
        // 16 at most, the newest ones: state 0 went when the 17th came, and with it the
        // base of everything after. The terminal shows the last state it could use.
        #expect(pair.client.heldScreenCount == 16)
        #expect(pair.client.statistics.maxHeldScreens == 16)
        #expect(pair.client.hostState == 16)
        #expect(pair.client.statistics.hostStatesApplied == 16)
        #expect(pair.client.statistics.hostDiffsWithUnknownBase == 24)
        #expect(pair.display().canonical == server.screens[16]!.canonical)
        // Once the server heard an acknowledgement it builds on that, and all is well.
        pair.deliver(server.instruction(from: 16, throwaway: 16))
        #expect(pair.client.hostState == 40)
        #expect(pair.client.heldScreenCount == 2)
    }

    @Test func theServersThrowawayNumberReleasesOlderStates() throws {
        var (pair, server) = try self.connected()
        for step in 1...10 {
            server.produce("\u{1b}[1;1Hstep \(step)")
            pair.deliver(server.instruction(from: UInt64(step - 1), throwaway: 0))
        }
        #expect(pair.client.heldScreenCount == 11)
        server.produce("\u{1b}[1;1Hx")
        pair.deliver(server.instruction(from: 8, throwaway: 8))
        // 8, 9, 10 and the new one.
        #expect(pair.client.heldScreenCount == 4)
        #expect(pair.client.hostState == 11)
        // A diff from a released state is of no use any more.
        server.produce("\u{1b}[1;1Hy")
        pair.deliver(server.instruction(from: 5, throwaway: 8))
        #expect(pair.client.hostState == 11)
        #expect(pair.client.statistics.hostDiffsWithUnknownBase == 1)
    }

    @Test func aLargeScreenHoldsFewerStates() throws {
        var config = MoshCore.Config.forTests
        config.maxHeldCells = 3 * 80 * 24
        var (pair, server) = try self.connected(config: config)
        for step in 1...8 {
            server.produce("\u{1b}[\(step);1Hstep \(step)")
            pair.deliver(server.instruction(from: UInt64(step - 1), throwaway: 0))
        }
        #expect(pair.client.heldScreenCount == 3)
        #expect(pair.client.hostState == 8)
    }

    /// Something the model does not know: the terminal still gets the server's bytes when
    /// they fit the state it shows, and the receiver works with one state until a repaint.
    @Test func anUnknownSequenceTurnsTheModelOffUntilTheNextRepaint() throws {
        var (pair, server) = try self.connected()
        server.produce("one")
        pair.deliver(server.instruction(from: 0))
        var odd = TransportInstruction()
        odd.oldNumber = 1
        odd.newNumber = 2
        odd.throwawayNumber = 1
        odd.diff = HostMessage(operations: [.hostBytes(Array("\u{1b}[2Linserted".utf8))]).encoded()
        pair.deliver(odd)
        #expect(pair.client.hostState == 2)
        #expect(pair.text.hasSuffix("\u{1b}[2Linserted"))
        #expect(pair.client.statistics.hostDiffsNotModelled == 1)
        #expect(pair.client.heldScreenCount == 0)
        #expect(pair.client.confirmedScreen == nil)
        // One state only now: a diff from the state before is dropped, one from ours fed.
        var late = TransportInstruction()
        late.oldNumber = 1
        late.newNumber = 3
        late.throwawayNumber = 1
        late.diff = HostMessage(operations: [.hostBytes(Array("zzz".utf8))]).encoded()
        pair.deliver(late)
        #expect(pair.client.hostState == 2)
        late.oldNumber = 2
        pair.deliver(late)
        #expect(pair.client.hostState == 3)
        #expect(pair.client.heldScreenCount == 0)
        // A repaint tells everything: the model is back.
        var repaint = TransportInstruction()
        repaint.oldNumber = 3
        repaint.newNumber = 4
        repaint.throwawayNumber = 3
        repaint.diff = HostMessage(operations: [
            .resize(cols: 90, rows: 30), .hostBytes(Array("\u{1b}[r\u{1b}[0m\u{1b}[H\u{1b}[2Jfresh\u{1b}[?25h".utf8)),
        ]).encoded()
        pair.deliver(repaint)
        #expect(pair.client.hostState == 4)
        #expect(pair.client.heldScreenCount == 1)
        #expect(pair.client.confirmedScreen?.text.first == "fresh")
        #expect(pair.client.confirmedScreen?.cols == 90)
    }

    /// A new size on a state we left: our own repaint of the new screen.
    @Test func aRepaintForANewSizeIsTakenFromAnEarlierHeldState() throws {
        var (pair, server) = try self.connected()
        server.produce("before")
        pair.deliver(server.instruction(from: 0))
        server.produce("\u{1b}[2;1Hmeanwhile")
        pair.deliver(server.instruction(from: 1))
        server.resize(cols: 100, rows: 30, text: "\u{1b}[r\u{1b}[0m\u{1b}[H\u{1b}[2Jbefore\r\nmeanwhile\r\nresized")
        let shown = pair.hostBytes.count
        pair.deliver(server.instruction(from: 1, throwaway: 1))
        #expect(pair.client.hostState == 3)
        let repaint = String(decoding: pair.hostBytes[shown...], as: UTF8.self)
        #expect(repaint.hasPrefix("\u{1b}[?25l\u{1b}[r\u{1b}[0m\u{1b}[H\u{1b}[2J"))
        #expect(repaint.contains("resized"))
        #expect(pair.client.confirmedScreen?.cols == 100)
        // The next frame, in the new size, on the state before the repaint we never held
        // in that size: a diff again.
        server.produce("\u{1b}[4;1Hafter")
        pair.deliver(server.instruction(from: 3))
        var display = HostScreen(cols: 100, rows: 30)
        display.feed(Array(pair.hostBytes[shown...]))
        #expect(display.canonical == server.screens[4]!.canonical)
    }

    @Test func theEchoAcknowledgementOfTheShownStateIsKnown() throws {
        var (pair, server) = try self.connected()
        #expect(pair.client.echoAcknowledged == nil)
        server.produce("a")
        pair.deliver(server.instruction(from: 0, echoAck: 7))
        #expect(pair.client.echoAcknowledged == 7)
        // A frame that does not mention it keeps its base's.
        server.produce("b")
        pair.deliver(server.instruction(from: 1))
        #expect(pair.client.echoAcknowledged == 7)
        // Built on the state before the acknowledgement moved: the frame says so again.
        server.produce("c")
        pair.deliver(server.instruction(from: 1, throwaway: 1, echoAck: 9))
        #expect(pair.client.echoAcknowledged == 9)
        #expect(pair.client.upcomingInputState > pair.client.inputAcked)
    }

    /// A process that resumes a session starts without any screen: nothing is held until
    /// the repaint, and the repaint path is the one from before.
    @Test func aResumedSessionHoldsNothingUntilItsRepaint() throws {
        var pair = try Pair()
        pair.connect()
        pair.server.produce(Array("old process".utf8))
        pair.deliver(pair.server.frame())
        pair.run(for: 30)
        let snapshot = pair.client.snapshot(
            host: "192.0.2.1", port: 60001, key: ScriptedServer.key, createdAt: Date(timeIntervalSince1970: 0))
        var client = try MoshCore(
            resuming: snapshot, cols: 80, rows: 24, config: .forTests, wallClockMilliseconds: 1_700_000_000_000, now: 0,
            random: SeededGenerator(seed: 3))
        #expect(client.heldScreenCount == 0)
        #expect(client.confirmedScreen == nil)
        var server = pair.server
        for datagram in client.drain().datagrams { server.receive(datagram) }
        // The nudge's repaint (80x25): adopted, held, not shown.
        for datagram in server.frame() { client.receive(datagram, now: 30) }
        var output = client.drain()
        #expect(output.hostBytes.isEmpty)
        #expect(client.receiverSynced)
        #expect(client.heldScreenCount == 1)
        #expect(client.confirmedScreen?.rows == 25)
        // The repaint for the real size.
        for datagram in output.datagrams { server.receive(datagram) }
        for datagram in server.frame() { client.receive(datagram, now: 60) }
        output = client.drain()
        #expect(String(decoding: output.hostBytes, as: UTF8.self).contains("<repaint 80x24>"))
        #expect(client.confirmedScreen?.rows == 24)
    }

    /// Random networks with real screen contents: whatever is lost, duplicated or
    /// reordered, the terminal ends up with the server's screen; and with copies of
    /// earlier states far fewer frames are of no use than without.
    /// CPU-bound: its cases run one after the other, so that the tests with deadlines beside
    /// it (loopback sockets) are not starved.
    @Test(.serialized, arguments: [1, 2, 3, 4, 5, 6, 7, 8] as [UInt64])
    func convergesOverAnUnreliableNetworkWithScreens(seed: UInt64) throws {
        func run(_ config: MoshCore.Config) throws -> Pair {
            let (pair, typed) = try MoshCoreTests.unreliableNetwork(seed: seed, config: config, screens: true) { generator in
                var bytes: [UInt8] = []
                for _ in 0..<Int.random(in: 1...6, using: &generator) {
                    bytes += ScreenScript.step(cols: 80, rows: 24, &generator)
                }
                return bytes
            }
            let expected = pair.server.screens![pair.server.newestState]!
            #expect(pair.display().canonical == expected.canonical, "seed \(seed): the screen differs")
            #expect(pair.server.typed == typed, "seed \(seed): input differs")
            #expect(pair.client.hostState == pair.server.newestState)
            return pair
        }
        let with = try run(.forTests)
        let without = try run(.withoutScreenModel)
        #expect(with.client.confirmedScreen?.canonical == with.display().canonical)
        #expect(with.client.statistics.hostDiffsRebased > 0)
        #expect(with.client.statistics.hostDiffsNotModelled == 0)
        #expect(with.client.statistics.hostDiffsRepainted == 0)
        #expect(with.client.heldScreenCount <= 16)
        #expect(
            with.client.statistics.hostDiffsWithUnknownBase * 2 < without.client.statistics.hostDiffsWithUnknownBase,
            "seed \(seed): \(with.client.statistics.hostDiffsWithUnknownBase) against \(without.client.statistics.hostDiffsWithUnknownBase)")
    }
}
