import Foundation
import Testing

@testable import MoshKit

/// A client core and a scripted server with helpers to pass datagrams by hand.
struct Pair {
    var client: MoshCore
    var server = ScriptedServer()
    var now: UInt64 = 1000
    var hostBytes: [UInt8] = []
    var events: [MoshCore.Event] = []
    var outbox: [[UInt8]] = []

    init(config: MoshCore.Config = .forTests, cols: Int = 80, rows: Int = 24) throws {
        self.client = try MoshCore(key: ScriptedServer.key, cols: cols, rows: rows, config: config, now: 1000)
    }

    /// Collects what the client produced; returns its datagrams.
    @discardableResult
    mutating func drain() -> [[UInt8]] {
        let output = self.client.drain()
        self.hostBytes += output.hostBytes
        self.events += output.events
        return output.datagrams
    }

    /// Ticks the client and hands everything it sends to the server.
    @discardableResult
    mutating func flushToServer() -> [TransportInstruction] {
        self.client.tick(now: self.now)
        let datagrams = self.outbox + self.drain()
        self.outbox = []
        return datagrams.compactMap { self.server.receive($0) }
    }

    /// Hands server datagrams to the client. What the client sends in direct response waits
    /// in `outbox` for the next `flushToServer()`.
    mutating func deliver(_ datagrams: [[UInt8]]) {
        for datagram in datagrams { self.client.receive(datagram, now: self.now) }
        self.outbox += self.drain()
    }

    /// Lets time pass in steps of 1 ms, delivering client datagrams to the server.
    @discardableResult
    mutating func run(for milliseconds: UInt64) -> [TransportInstruction] {
        var instructions: [TransportInstruction] = []
        for _ in 0..<milliseconds {
            self.now += 1
            instructions += self.flushToServer()
        }
        return instructions
    }

    /// Initial exchange: size announcement, acknowledged by the server.
    mutating func connect() {
        self.flushToServer()
        self.deliver(self.server.frame())
        self.run(for: 50)
    }

    var text: String { String(decoding: self.hostBytes, as: UTF8.self) }
}

@Suite struct MoshCoreTests {
    // MARK: Start

    @Test func firstDatagramAnnouncesTheTerminalSize() throws {
        var pair = try Pair(cols: 132, rows: 43)
        pair.client.tick(now: pair.now)
        let datagrams = pair.drain()
        #expect(datagrams.count == 1)
        // Sequence 0, direction bit clear.
        #expect(Array(datagrams[0].prefix(8)) == [0, 0, 0, 0, 0, 0, 0, 0])
        let packet = try pair.server.codec.open(datagrams[0], from: .toServer)
        #expect(packet.timestamp == 1000)
        #expect(packet.timestampReply == MoshPacket.noTimestampReply)
        let fragment = try #require(Fragment(decoding: packet.payload))
        #expect(fragment.id == 1)
        #expect(fragment.isFinal)
        let step1 = pair.server.receive(datagrams[0])
        let instruction = try #require(step1)
        #expect(instruction.protocolVersion == 2)
        #expect(instruction.oldNumber == 0)
        #expect(instruction.newNumber == 1)
        #expect(instruction.ackNumber == 0)
        #expect(instruction.throwawayNumber == 0)
        #expect(pair.server.resizes.map { [$0.cols, $0.rows] } == [[132, 43]])
        #expect(pair.events.isEmpty)
    }

    @Test func connectedOnlyAfterAnAuthenticDatagram() throws {
        var pair = try Pair()
        pair.flushToServer()
        // Garbage, a datagram under another key, and our own datagram reflected.
        pair.deliver([[1, 2, 3], [UInt8](repeating: 7, count: 80)])
        var stranger = ScriptedServer(key: [UInt8](repeating: 3, count: 16))
        pair.deliver(stranger.frame())
        var echoClient = try MoshCore(key: ScriptedServer.key, cols: 80, rows: 24, config: .forTests, now: 0)
        echoClient.tick(now: 0)
        pair.deliver(echoClient.drain().datagrams)
        #expect(pair.events.isEmpty)
        #expect(pair.client.statistics.datagramsRejected == 4)

        pair.deliver(pair.server.frame())
        #expect(pair.events == [.connected])
        #expect(pair.client.hasContact)
    }

    @Test func retransmitsTheFirstDatagramWithBackoffUntilAnswered() throws {
        var pair = try Pair()
        var sendTimes: [UInt64] = []
        for _ in 0..<8000 {
            pair.client.tick(now: pair.now)
            if !pair.drain().isEmpty { sendTimes.append(pair.now - 1000) }
            pair.now += 1
        }
        // RTO 1000 ms before any RTT sample, doubled per attempt, capped at the heartbeat interval.
        #expect(sendTimes == [0, 1000, 3000, 6000])
        // All copies carry the same state number: a retransmission allocates nothing.
        #expect(pair.client.sequenceForTesting == 4)
    }

    // MARK: Input

    /// Connected, with a round-trip time of 80 ms measured (send interval 40 ms), and idle.
    func idlePair(config: MoshCore.Config = .forTests) throws -> Pair {
        var pair = try Pair(config: config)
        pair.flushToServer()
        pair.now += 80
        pair.deliver(pair.server.frame(timestampReply: 1000))
        pair.run(for: 500)
        #expect(pair.client.rtt.sendInterval == 40)
        pair.server.instructionsReceived = []
        return pair
    }

    /// Rule T-7: no collection delay for a key typed while nothing was sent recently.
    @Test func aKeystrokeTypedWhileIdleLeavesAtOnce() throws {
        var pair = try self.idlePair()
        pair.client.userInput(Array("a".utf8), now: pair.now)
        let sent = pair.run(for: 1)
        #expect(sent.count == 1)
        #expect(pair.server.typed == Array("a".utf8))
        // Also right after a heartbeat, which is no data send.
        pair.deliver(pair.server.frame())
        pair.run(for: 3000)
        #expect(!pair.server.instructionsReceived.isEmpty)
        pair.now += 1
        pair.client.userInput(Array("b".utf8), now: pair.now)
        let step2 = pair.run(for: 1)
        #expect(step2.count == 1)
        #expect(pair.server.typed == Array("ab".utf8))
        // Bytes written back to back share that datagram.
        pair.deliver(pair.server.frame())
        pair.run(for: 500)
        pair.client.userInput(Array("c".utf8), now: pair.now)
        pair.client.userInput(Array("d".utf8), now: pair.now)
        let step3 = pair.run(for: 1)
        #expect(step3.count == 1)
        #expect(pair.server.typed == Array("abcd".utf8))
    }

    /// Rule T-2 for input: keys typed faster than the send interval share a datagram.
    @Test func keystrokesFasterThanTheSendIntervalAreBatched() throws {
        var pair = try self.idlePair()
        pair.client.userInput(Array("a".utf8), now: pair.now)
        #expect(pair.run(for: 1).count == 1)
        let start = pair.now
        pair.now += 5
        pair.client.userInput(Array("b".utf8), now: pair.now)
        pair.now += 10
        pair.client.userInput(Array("c".utf8), now: pair.now)
        #expect(pair.flushToServer().isEmpty)
        // Nothing until 40 ms after the first key's datagram, then both keys at once.
        let quiet = pair.run(for: start + 39 - pair.now)
        #expect(quiet.isEmpty)
        let sent = pair.run(for: 1)
        #expect(sent.count == 1)
        #expect(pair.server.typed == Array("abc".utf8))
    }

    /// An acknowledgement (or any send without new input) does not count for the send
    /// interval: the key typed right after it leaves at once.
    @Test func anAcknowledgementDoesNotDelayTheNextKeystroke() throws {
        var pair = try self.idlePair()
        pair.server.produce(Array("x".utf8))
        pair.deliver(pair.server.frame())
        let acks = pair.flushToServer()
        #expect(acks.count == 1)
        #expect(acks.first?.diff.isEmpty == true)
        pair.now += 1
        pair.client.userInput(Array("a".utf8), now: pair.now)
        let sent = pair.run(for: 1)
        #expect(sent.count == 1)
        #expect(sent.first?.ackNumber == pair.server.newestState)
        #expect(pair.server.typed == Array("a".utf8))
        // A repeated acknowledgement for a diff we cannot use: the same.
        pair.now += 45
        pair.server.produce(Array("y".utf8))
        pair.server.produce(Array("z".utf8))
        pair.deliver(pair.server.frame(from: pair.client.hostState + 1))
        pair.flushToServer()
        pair.now += 1
        pair.client.userInput(Array("b".utf8), now: pair.now)
        #expect(pair.run(for: 1).count == 1)
        #expect(pair.server.typed == Array("ab".utf8))
    }

    @Test func keystrokesAreAcknowledgedAndNotRepeated() throws {
        var pair = try Pair()
        pair.connect()
        #expect(pair.client.inputAcked == 1)
        pair.server.instructionsReceived = []

        pair.client.userInput(Array("l".utf8), now: pair.now)
        pair.client.userInput(Array("s".utf8), now: pair.now + 2)
        let sent = pair.run(for: 300)
        #expect(sent.first?.oldNumber == 1)
        #expect(sent.first?.throwawayNumber == 1)
        #expect(sent.filter { !$0.diff.isEmpty && $0.newNumber == sent.first?.newNumber }.count == sent.count)
        #expect(pair.server.typed == Array("ls".utf8))

        // The server acknowledges; from then on nothing is retransmitted.
        pair.deliver(pair.server.frame())
        #expect(pair.client.inputAcked == pair.server.newestInput)
        let acked = pair.client.inputAcked
        pair.server.instructionsReceived = []
        pair.run(for: 2000)
        #expect(pair.server.instructionsReceived.allSatisfy { $0.diff.isEmpty && $0.oldNumber == acked && $0.newNumber == acked })

        pair.client.userInput(Array("\r".utf8), now: pair.now)
        pair.run(for: 300)
        #expect(pair.server.typed == Array("ls\r".utf8))
    }

    @Test func unacknowledgedInputIsResentInFullFromTheAcknowledgedState() throws {
        var pair = try Pair()
        pair.connect()
        // The server hears nothing for a while.
        pair.client.userInput(Array("a".utf8), now: pair.now)
        for _ in 0..<400 {
            pair.now += 1
            pair.client.tick(now: pair.now)
            pair.drain()
        }
        pair.client.userInput(Array("b".utf8), now: pair.now)
        for _ in 0..<400 {
            pair.now += 1
            pair.client.tick(now: pair.now)
            pair.drain()
        }
        pair.client.userInput(Array("c".utf8), now: pair.now)
        // Now one datagram gets through: it must carry everything since state 1.
        let received = pair.run(for: 400)
        let last = try #require(received.last)
        #expect(last.oldNumber == 1)
        #expect(try UserMessage(decoding: last.diff).actions.compactMap { action -> [UInt8]? in
            if case .keys(let keys) = action { return keys }
            return nil
        }.flatMap { $0 } == Array("abc".utf8))
        #expect(pair.server.typed == Array("abc".utf8))
        pair.deliver(pair.server.frame())
        #expect(pair.client.inputAcked == last.newNumber)
    }

    @Test func aLateAckForAnOlderStateKeepsTheRest() throws {
        var pair = try Pair()
        pair.connect()
        pair.client.userInput(Array("a".utf8), now: pair.now)
        // Without an RTT sample the send interval is 250 ms.
        pair.run(for: 300)
        #expect(pair.server.typed == Array("a".utf8))
        let ackForA = pair.server.frame()
        pair.client.userInput(Array("b".utf8), now: pair.now)
        pair.run(for: 400)
        #expect(pair.server.typed == Array("ab".utf8))
        // The acknowledgement for "a" arrives late.
        pair.deliver(ackForA)
        #expect(pair.client.inputAcked == 2)
        // The next datagram carries only "b", based on state 2.
        pair.server.instructionsReceived = []
        pair.run(for: 1500)
        let next = try #require(pair.server.instructionsReceived.last)
        #expect(next.oldNumber == 2)
        #expect(try UserMessage(decoding: next.diff).actions == [.keys(Array("b".utf8))])
        // An acknowledgement for a state we never sent is ignored.
        var bogus = TransportInstruction()
        bogus.ackNumber = 999
        bogus.newNumber = pair.server.newestState
        bogus.oldNumber = pair.server.newestState
        pair.deliver(pair.server.datagrams(for: bogus))
        #expect(pair.client.inputAcked == 2)
    }

    @Test func atMostThirtyTwoUnacknowledgedStates() throws {
        var pair = try Pair()
        pair.connect()
        var numbers = Set<UInt64>()
        for i in 0..<100 {
            pair.client.userInput([UInt8(65 + i % 26)], now: pair.now)
            for _ in 0..<300 {
                pair.now += 1
                pair.client.tick(now: pair.now)
                for datagram in pair.drain() {
                    // Peek without letting the server apply anything.
                    var observer = ScriptedServer()
                    if let instruction = observer.receive(datagram) { numbers.insert(instruction.newNumber) }
                }
            }
        }
        #expect(numbers.count == 32)
        // Once the server is reachable again, everything arrives, in order, exactly once.
        for _ in 0..<40 {
            pair.run(for: 300)
            pair.deliver(pair.server.frame())
        }
        #expect(pair.server.typed == (0..<100).map { UInt8(65 + $0 % 26) })
    }

    @Test func largePasteIsWindowedAndFragmented() throws {
        var config = MoshCore.Config.forTests
        config.inputWindowBytes = 4096
        var pair = try Pair(config: config)
        pair.connect()
        let paste = (0..<50_000).map { UInt8(truncatingIfNeeded: $0 % 251) }
        let step3 = pair.client.userInput(paste, now: pair.now)
        #expect(step3)
        var maxDatagram = 0
        var maxDiff = 0
        for _ in 0..<400 {
            pair.now += 5
            pair.client.tick(now: pair.now)
            for datagram in pair.drain() {
                maxDatagram = max(maxDatagram, datagram.count)
                if let instruction = pair.server.receive(datagram) { maxDiff = max(maxDiff, instruction.diff.count) }
            }
            pair.deliver(pair.server.frame())
        }
        #expect(pair.server.typed == paste)
        #expect(maxDatagram <= 1200)
        #expect(maxDatagram > 1100)
        // Roughly one window per state, not the whole paste again and again.
        #expect(maxDiff < 6000)

        var small = MoshCore.Config.forTests
        small.maxPendingInputBytes = 10
        var limited = try Pair(config: small)
        limited.connect()
        let step4 = limited.client.userInput([UInt8](repeating: 1, count: 11), now: limited.now)
        #expect(!step4)
        let step5 = limited.client.userInput([UInt8](repeating: 1, count: 5), now: limited.now)
        #expect(step5)
    }

    @Test func resizeIsSentOnceAndOnlyWhenChanged() throws {
        var pair = try Pair()
        pair.connect()
        pair.client.resize(cols: 80, rows: 24, now: pair.now)
        pair.client.resize(cols: 100, rows: 30, now: pair.now)
        pair.run(for: 300)
        pair.deliver(pair.server.frame())
        pair.run(for: 300)
        #expect(pair.server.resizes.map { [$0.cols, $0.rows] } == [[80, 24], [100, 30]])
        #expect(pair.client.cols == 100)
    }

    /// Rule S-14: the stock server does nothing when two size changes arrive together and
    /// end at its old size, although the terminal on our side was resized twice. So a
    /// size is only sent once the repaint for the one before it has arrived.
    @Test func aSizeChangeWaitsForTheRepaintOfTheOneBefore() throws {
        var pair = try Pair()
        pair.connect()
        pair.run(for: 400)  // the wait for the first size (80x24, no repaint) is over
        pair.client.resize(cols: 100, rows: 30, now: pair.now)
        pair.run(for: 5)
        #expect(pair.server.size == (100, 30))
        // Back at once, and to other sizes on the way: nothing leaves yet.
        pair.client.resize(cols: 90, rows: 28, now: pair.now)
        pair.client.resize(cols: 80, rows: 24, now: pair.now)
        pair.run(for: 100)
        #expect(pair.server.size == (100, 30))
        // The repaint in 100x30 arrives: now the newest wanted size goes out, and only it.
        pair.deliver(pair.server.frame())
        #expect(pair.text.hasSuffix("<repaint 100x30>"))
        pair.run(for: 5)
        #expect(pair.server.size == (80, 24))
        #expect(pair.server.instructionsReceived.allSatisfy { instruction in
            guard let message = try? UserMessage(decoding: instruction.diff) else { return false }
            return !message.actions.contains(.resize(cols: 90, rows: 28))
        })
        pair.deliver(pair.server.frame())
        #expect(pair.text.hasSuffix("<repaint 80x24>"))
        // The same size again is nothing.
        pair.server.instructionsReceived = []
        pair.client.resize(cols: 80, rows: 24, now: pair.now)
        pair.run(for: 50)
        #expect(pair.server.instructionsReceived.allSatisfy { $0.diff.isEmpty })
    }

    /// The wait ends with the first host state the server made after it had the size,
    /// with or without a repaint (the first size often is the server's own).
    @Test func aSizeIsNotWaitedForOnceTheServerHasIt() throws {
        // A long wait, so that only the server's answer can end it here.
        var config = MoshCore.Config.forTests
        config.sizeChangeWait = 5000
        config.sizeChangeWaitMax = 5000
        var pair = try Pair(config: config)
        pair.flushToServer()
        // The first screen: made after the server had our size, which is its own.
        pair.server.produce(Array("$ ".utf8))
        pair.deliver(pair.server.frame())
        pair.client.resize(cols: 100, rows: 30, now: pair.now)
        pair.run(for: 260)
        #expect(pair.server.size == (100, 30))
        // A frame the server made before it had the new size does not end the wait.
        var stale = TransportInstruction()
        stale.oldNumber = pair.client.hostState
        stale.newNumber = pair.client.hostState + 1
        stale.ackNumber = pair.client.inputAcked
        stale.diff = HostMessage(operations: [.hostBytes(Array("x".utf8))]).encoded()
        pair.server.produce(Array("x".utf8))
        pair.deliver(pair.server.datagrams(for: stale))
        #expect(pair.text.hasSuffix("x"))
        pair.client.resize(cols: 80, rows: 24, now: pair.now)
        pair.run(for: 260)
        #expect(pair.server.size == (100, 30))
        pair.deliver(pair.server.frame())
        pair.run(for: 260)
        #expect(pair.server.size == (80, 24))
    }

    /// The wait is bounded: a repaint that never comes (the server already had that size)
    /// does not hold the next size back for long.
    @Test func aSizeChangeDoesNotWaitForeverForARepaint() throws {
        var pair = try Pair()
        pair.connect()
        pair.run(for: 400)
        pair.client.resize(cols: 100, rows: 30, now: pair.now)
        pair.run(for: 5)
        pair.client.resize(cols: 120, rows: 40, now: pair.now)
        pair.run(for: 250)
        #expect(pair.server.size == (100, 30))
        pair.run(for: 60)
        #expect(pair.server.size == (120, 40))
        // Another size and back to the queued one before its wait is over: nothing more.
        pair.client.resize(cols: 90, rows: 28, now: pair.now)
        pair.client.resize(cols: 120, rows: 40, now: pair.now)
        pair.run(for: 500)
        #expect(pair.server.size == (120, 40))
        #expect(pair.server.resizes.map { [$0.cols, $0.rows] }.contains([90, 28]) == false)
    }

    // MARK: Host output

    /// The receiver without copies of earlier states (rules S-3, S-13): what it does while
    /// the screen model is off, which is after a diff the model does not know and before
    /// the repaint of a resume. With the model: "Held screens" below.
    @Test func appliesADiffOnlyToTheStateItWasMadeFrom() throws {
        var pair = try Pair(config: .withoutScreenModel)
        pair.connect()
        pair.server.produce(Array("A".utf8))  // state 1
        let first = pair.server.frame(from: 0)
        pair.server.produce(Array("B".utf8))  // state 2
        let secondFromZero = pair.server.frame(from: 0)  // "AB" on top of state 0
        let secondFromOne = pair.server.frame(from: 1)  // "B" on top of state 1
        pair.server.produce(Array("C".utf8))  // state 3
        let thirdFromTwo = pair.server.frame(from: 2)

        pair.deliver(first)
        #expect(pair.text == "A")
        #expect(pair.client.hostState == 1)
        // A diff from a state we do not have yet.
        pair.deliver(thirdFromTwo)
        #expect(pair.text == "A")
        #expect(pair.client.statistics.hostDiffsWithUnknownBase == 1)
        // A diff from the state we left that does not begin with what the terminal got
        // since then ("A"): it cannot be continued.
        var other = TransportInstruction()
        other.oldNumber = 0
        other.newNumber = 2
        other.diff = HostMessage(operations: [.hostBytes(Array("xB".utf8))]).encoded()
        pair.deliver(pair.server.datagrams(for: other))
        #expect(pair.text == "A")
        #expect(pair.client.hostState == 1)
        #expect(pair.client.statistics.hostDiffsWithUnknownBase == 2)
        // Nor one that is shorter than that.
        other.diff = HostMessage(operations: []).encoded()
        pair.deliver(pair.server.datagrams(for: other))
        #expect(pair.client.hostState == 1)
        #expect(pair.client.statistics.hostDiffsWithUnknownBase == 3)

        // "AB" on top of state 0: the terminal has had the "A"; only "B" is new. A client
        // that fed all of it would show "AAB".
        pair.deliver(secondFromZero)
        #expect(pair.text == "AB")
        #expect(pair.client.hostState == 2)
        #expect(pair.client.statistics.hostDiffsContinued == 1)
        // The same state again, from another base: nothing.
        pair.deliver(secondFromOne)
        #expect(pair.text == "AB")
        // The newest state from an earlier one ("BC" on top of state 1): only "C" is new.
        pair.deliver(pair.server.frame(from: 1))
        #expect(pair.text == "ABC")
        #expect(pair.client.hostState == 3)
        // Retransmissions of a state we already hold change nothing (fresh datagrams).
        pair.deliver(pair.server.frame(from: 0))
        pair.deliver(pair.server.frame(from: 2))
        #expect(pair.text == "ABC")
        #expect(pair.client.hostState == 3)
        #expect(pair.client.statistics.hostStatesApplied == 3)
    }

    /// Rule S-13 without a rest: a diff from an earlier state with exactly the bytes the
    /// terminal got since then describes the screen we already show.
    @Test func adoptsADiffThatLeadsToTheScreenWeShow() throws {
        var pair = try Pair()
        pair.connect()
        let base = pair.client.hostState
        pair.server.produce(Array("A".utf8))
        pair.deliver(pair.server.frame(from: base))
        #expect(pair.text == "A")
        // The echo acknowledgement moved on (a keystroke arrived), the screen did not: a
        // new state, sent on the old base because our acknowledgement is still under way.
        pair.client.userInput(Array("k".utf8), now: pair.now)
        pair.run(for: 2)
        pair.server.produce([])
        let newest = pair.server.newestState
        pair.outbox = []
        pair.deliver(pair.server.frame(from: base))
        #expect(pair.text == "A")
        #expect(pair.client.hostState == newest)
        #expect(pair.client.statistics.hostStatesAdopted == 1)
        #expect(pair.client.statistics.hostDiffsWithUnknownBase == 0)
        // It is acknowledged at once, like an applied state.
        let acks = pair.flushToServer()
        #expect(acks.last?.ackNumber == newest)
        // The next diff builds on the adopted number.
        pair.server.produce(Array("B".utf8))
        pair.deliver(pair.server.frame(from: newest))
        #expect(pair.text == "AB")
    }

    /// Rule S-13 as it happens when typing over a slow link: every frame is built on the
    /// last state the server saw acknowledged, which is several frames behind.
    @Test func continuesDiffsFromEarlierStatesWhileAcknowledgementsLag() throws {
        var pair = try Pair()
        pair.connect()
        let base = pair.client.hostState
        var frames: [[[UInt8]]] = []
        for letter in ["a", "b", "c"] {
            pair.server.produce(Array(letter.utf8))
            frames.append(pair.server.frame(from: base))  // "a", "ab", "abc" on the same base
        }
        pair.server.produce(Array("d".utf8))
        let fromFirst = pair.server.frame(from: base + 1)  // "bcd" on the state after "a"
        pair.server.produce([])
        let emptyFromSecond = pair.server.frame(from: base + 2)  // "cd" on the state after "ab"
        pair.server.produce(Array("e".utf8))
        let last = pair.server.frame(from: base + 4)

        for frame in frames { pair.deliver(frame) }
        #expect(pair.text == "abc")
        #expect(pair.client.hostState == base + 3)
        pair.deliver(fromFirst)
        #expect(pair.text == "abcd")
        pair.deliver(emptyFromSecond)
        #expect(pair.text == "abcd")
        #expect(pair.client.hostState == base + 5)
        // From the state before the adopted one: the terminal passed it, nothing was fed since.
        pair.deliver(last)
        #expect(pair.text == "abcde")
        #expect(pair.client.statistics.hostDiffsWithUnknownBase == 0)
        #expect(pair.client.statistics.hostDiffsContinued == 5)
        #expect(pair.client.statistics.hostStatesAdopted == 1)
    }

    /// A repaint in another size ends what can be continued: only its own base counts.
    @Test func aResizeDiffIsNeverContinued() throws {
        var pair = try Pair(config: .withoutScreenModel)
        pair.connect()
        let base = pair.client.hostState
        pair.server.produce(Array("A".utf8))
        pair.deliver(pair.server.frame(from: base))
        var repaint = TransportInstruction()
        repaint.oldNumber = base
        repaint.newNumber = base + 2
        repaint.diff = HostMessage(operations: [.resize(cols: 90, rows: 30), .hostBytes(Array("A<repaint>".utf8))]).encoded()
        pair.deliver(pair.server.datagrams(for: repaint))
        #expect(pair.text == "A")
        #expect(pair.client.statistics.hostDiffsWithUnknownBase == 1)
        repaint.oldNumber = base + 1
        pair.deliver(pair.server.datagrams(for: repaint))
        #expect(pair.text == "AA<repaint>")
        // Nothing from before the repaint can be continued afterwards.
        var late = TransportInstruction()
        late.oldNumber = base
        late.newNumber = base + 3
        late.diff = HostMessage(operations: [.hostBytes(Array("AA<repaint>!".utf8))]).encoded()
        pair.deliver(pair.server.datagrams(for: late))
        #expect(pair.text == "AA<repaint>")
        #expect(pair.client.statistics.hostDiffsWithUnknownBase == 2)
    }

    @Test func replayedDatagramsAreIgnored() throws {
        var pair = try Pair()
        pair.connect()
        pair.server.produce(Array("once".utf8))
        let frame = pair.server.frame()
        pair.deliver(frame)
        let rejected = pair.client.statistics.datagramsRejected
        pair.deliver(frame)
        pair.deliver(frame)
        #expect(pair.text == "once")
        #expect(pair.client.statistics.datagramsRejected == rejected + 2)
    }

    /// Rule T-8: the acknowledgement of an applied state leaves with the same step.
    @Test func acknowledgesAppliedStatesAtOnceAndUnusableOnesAgain() throws {
        var pair = try Pair()
        pair.connect()
        pair.server.instructionsReceived = []
        pair.server.produce(Array("x".utf8))
        pair.deliver(pair.server.frame())
        #expect(pair.outbox.count == 1)
        let acks = pair.flushToServer()
        #expect(acks.count == 1)
        #expect(acks.first?.ackNumber == pair.server.newestState)
        #expect(pair.server.clientAcked == pair.server.newestState)
        let step6 = pair.run(for: 100)
        #expect(step6.isEmpty)

        // A diff we cannot use (its base is a state we never had): tell the server again
        // what we hold.
        let held = pair.client.hostState
        var unusable = TransportInstruction()
        unusable.oldNumber = held + 1
        unusable.newNumber = held + 2
        unusable.diff = HostMessage(operations: [.hostBytes(Array("y".utf8))]).encoded()
        pair.deliver(pair.server.datagrams(for: unusable))
        #expect(pair.text == "x")
        let again = pair.run(for: 25)
        #expect(again.count == 1)
        #expect(again[0].ackNumber == held)
        // And nothing more until something happens (no ack storm).
        let step7 = pair.run(for: 1000)
        #expect(step7.isEmpty)
    }

    @Test func reassemblesAFragmentedInstructionInAnyOrder() throws {
        var pair = try Pair()
        pair.connect()
        pair.server.fragmentSize = 100
        let screen = (0..<5000).map { UInt8(truncatingIfNeeded: 32 + $0 % 90) }
        pair.server.produce(screen)
        var frame = pair.server.frame()
        #expect(frame.count > 40)
        var generator = SeededGenerator(seed: 11)
        frame.shuffle(using: &generator)
        // One fragment is lost: nothing may come out.
        let lost = frame.removeLast()
        pair.deliver(frame)
        #expect(pair.hostBytes.isEmpty)
        pair.deliver([lost])
        #expect(pair.hostBytes == screen)
    }

    @Test func malformedInstructionsAreDroppedWithoutEffect() throws {
        var pair = try Pair()
        pair.connect()
        let state = pair.client.hostState
        func packet(_ payload: [UInt8]) -> [UInt8] {
            let packet = MoshPacket(sequence: pair.server.sequence, timestamp: 0, timestampReply: 0xffff, payload: payload)
            return try! pair.server.codec.seal(direction: .toClient, packet: packet)
        }
        // Authentic datagrams with broken contents: no fragment header, bad zlib, bad protobuf,
        // wrong version, a diff that is not a host message.
        pair.deliver([packet([1, 2])])
        pair.server.sequence += 1
        pair.deliver([packet(Fragment(id: 900, number: 0, isFinal: true, contents: [1, 2, 3, 4, 5, 6, 7]).encoded())])
        pair.server.sequence += 1
        pair.deliver([packet(Fragment(id: 901, number: 0, isFinal: true, contents: Zlib.compress([0x08])).encoded())])
        pair.server.sequence += 1
        pair.server.fragmentID = 902
        var wrongVersion = TransportInstruction()
        wrongVersion.protocolVersion = 3
        wrongVersion.oldNumber = state
        wrongVersion.newNumber = state + 1
        wrongVersion.diff = HostMessage(operations: [.hostBytes([65])]).encoded()
        pair.deliver(pair.server.datagrams(for: wrongVersion))
        var badDiff = TransportInstruction()
        badDiff.oldNumber = state
        badDiff.newNumber = state + 1
        badDiff.diff = [0x08, 0x01]
        pair.deliver(pair.server.datagrams(for: badDiff))
        #expect(pair.hostBytes.isEmpty)
        #expect(pair.client.hostState == state)

        // The session still works.
        pair.server.newestState = state
        pair.server.produce(Array("ok".utf8))
        pair.deliver(pair.server.frame(from: state))
        #expect(pair.text == "ok")
    }

    // MARK: Timing

    @Test func echoesTheServerTimestampPlusHoldTime() throws {
        // With a delayed acknowledgement, so that the timestamp is held for a while.
        var config = MoshCore.Config.forTests
        config.ackDelay = 10
        var pair = try Pair(config: config)
        pair.flushToServer()
        pair.server.produce(Array("x".utf8))
        pair.deliver(pair.server.frame(timestamp: 5000))
        pair.now += 7
        pair.client.tick(now: pair.now)
        pair.now += 3
        pair.client.tick(now: pair.now)
        let step8 = pair.drain()
        let datagram = try #require(step8.first)
        let packet = try pair.server.codec.open(datagram, from: .toServer)
        #expect(packet.timestampReply == 5010)
        #expect(packet.timestamp == UInt16(truncatingIfNeeded: pair.now))
        // The echo is sent once.
        pair.client.networkChanged(now: pair.now)
        let step9 = pair.drain()
        let next = try #require(step9.first)
        #expect(try pair.server.codec.open(next, from: .toServer).timestampReply == MoshPacket.noTimestampReply)

        // The reply never collides with the "no reply" marker, and wraps.
        pair.server.produce(Array("y".utf8))
        pair.deliver(pair.server.frame(timestamp: 0xfffe))
        pair.now += 1
        pair.client.networkChanged(now: pair.now)
        let step10 = pair.drain()
        let wrapped = try #require(step10.first)
        #expect(try pair.server.codec.open(wrapped, from: .toServer).timestampReply == 0xfffe)
    }

    @Test func measuresRoundTripTimeFromTimestampReplies() throws {
        // The clock jumps below stand for a wrapped timestamp, not for a suspended process.
        var config = MoshCore.Config.forTests
        config.pauseThreshold = .max
        var pair = try Pair(config: config)
        pair.flushToServer()
        #expect(pair.client.rtt.srtt == nil)
        pair.now = 1080
        pair.deliver(pair.server.frame(timestampReply: 1000))
        #expect(pair.client.rtt.srtt == 80)
        #expect(pair.client.rtt.sendInterval == 40)
        // The 16-bit clock wraps.
        pair.now = 65536 + 20
        pair.server.produce([65])
        pair.deliver(pair.server.frame(timestampReply: 65530))
        #expect(pair.client.rtt.srtt == 0.875 * 80 + 0.125 * 26)
        // Implausible samples (more than 10 s) are ignored.
        let before = pair.client.rtt
        pair.now += 30_000
        pair.server.produce([66])
        pair.deliver(pair.server.frame(timestampReply: UInt16(truncatingIfNeeded: pair.now - 20_000)))
        #expect(pair.client.rtt == before)
    }

    @Test func sendsAHeartbeatEveryThreeSecondsWhenIdle() throws {
        var pair = try Pair()
        pair.connect()
        pair.server.instructionsReceived = []
        var times: [UInt64] = []
        let start = pair.now
        for _ in 0..<10_000 {
            pair.now += 1
            if !pair.flushToServer().isEmpty { times.append(pair.now - start) }
        }
        #expect(times.count == 3)
        #expect(zip(times.dropFirst(), times).allSatisfy { $0 - $1 == 3000 })
        // A heartbeat allocates no state and repeats the acknowledgement.
        #expect(pair.server.instructionsReceived.allSatisfy { $0.newNumber == 1 && $0.oldNumber == 1 && $0.diff.isEmpty })
        #expect(pair.client.nextWakeup(now: pair.now).map { $0 > pair.now } == true)
    }

    @Test func aLongClockJumpCausesOneSendNotMany() throws {
        var pair = try Pair()
        pair.connect()
        pair.now += 3_600_000  // the device slept for an hour
        let step11 = pair.flushToServer()
        #expect(step11.count == 1)
        let step12 = pair.flushToServer()
        #expect(step12.isEmpty)
    }

    // MARK: Waking up (rules S-15, T-11)

    /// A connected pair whose client has a round-trip estimate of `rtt` ms.
    func wokenPair(rtt: UInt64 = 40, asleepFor pause: UInt64 = 600_000) throws -> Pair {
        var pair = try Pair()
        pair.connect()
        pair.server.produce([65])
        pair.deliver(pair.server.frame(timestampReply: UInt16(truncatingIfNeeded: pair.now - rtt)))
        pair.run(for: 500)
        #expect(pair.client.rtt.srtt != nil)
        pair.server.instructionsReceived = []
        pair.events = []
        pair.now += pause
        return pair
    }

    @Test func wakingUpSendsAProbeTheServerAnswersAtOnce() throws {
        var pair = try wokenPair()
        let acked = pair.client.inputAcked
        // The first thing that happens after the pause, whatever it is, sends: no timer
        // is waited for, although the last heartbeat is "ten minutes ago".
        #expect(pair.client.isPause(now: pair.now))
        let sent = pair.flushToServer()
        #expect(sent.count == 1)
        // Not a heartbeat (old = new), which stock mosh-server leaves unanswered: a new
        // input state that repeats the size the server has.
        #expect(sent[0].oldNumber == acked)
        #expect(sent[0].newNumber > acked)
        #expect(try UserMessage(decoding: sent[0].diff).actions == [.resize(cols: 80, rows: 24)])
        // The server neither resized nor repainted.
        #expect(pair.server.size == (80, 24))
        #expect(pair.server.newestState == 1)
        #expect(pair.client.statistics.pausesDetected == 1)
        #expect(pair.client.statistics.wakeProbesQueued == 1)
        #expect(!pair.client.isPause(now: pair.now))
        // Its answer acknowledges the probe; nothing is left to retransmit.
        pair.deliver(pair.server.frame())
        #expect(pair.client.inputAcked == sent[0].newNumber)
        let later = pair.run(for: 2000)
        // (An acknowledgement of the server's frame may follow; the probe is not repeated.)
        #expect(later.allSatisfy { $0.diff.isEmpty })
        #expect(pair.events.isEmpty)
    }

    @Test(arguments: [5000, 60_000, 600_000, 36_000_000] as [UInt64])
    func silenceIsCountedFromTheWakeUp(pause: UInt64) throws {
        var pair = try wokenPair(asleepFor: pause)
        let wokeAt = pair.now
        pair.flushToServer()
        // The time spent asleep is not silence…
        #expect(pair.events.isEmpty)
        #expect(pair.client.hasContact)
        #expect(pair.client.silence(now: pair.now) == 0)
        // …and without an answer "no contact" is reported 3 s after waking up.
        pair.run(for: 2998)
        #expect(pair.events.isEmpty)
        #expect(pair.client.nextWakeup(now: pair.now).map { $0 <= wokeAt + 3000 } == true)
        pair.run(for: 3)
        #expect(pair.events == [.contactLost])
        #expect(pair.client.silence(now: pair.now) < 3100)
        // Heard again: back to the ordinary threshold.
        pair.deliver(pair.server.frame())
        #expect(pair.events == [.contactLost, .contactRestored])
        pair.events = []
        pair.run(for: 4990)
        #expect(pair.events.isEmpty)
        pair.run(for: 20)
        #expect(pair.events == [.contactLost])
    }

    @Test func aShortPauseBelowTheThresholdIsNotAPause() throws {
        var pair = try wokenPair(asleepFor: 900)
        #expect(!pair.client.isPause(now: pair.now))
        let sent = pair.flushToServer()
        #expect(sent.isEmpty)
        #expect(pair.client.statistics.pausesDetected == 0)
    }

    @Test func staleTimingIsForgottenAfterAPause() throws {
        // A slow link before the pause: the retransmission timeout is at its maximum.
        var pair = try wokenPair(rtt: 900)
        #expect(pair.client.rtt.rto == 1000)
        let wokeAt = pair.now
        var times: [UInt64] = []
        if !pair.flushToServer().isEmpty { times.append(0) }
        #expect(pair.client.rtt.srtt == nil)
        // The probe is repeated quickly while the server is not heard (the first copies
        // may have left through a dead socket): after 100, 200, 400, 800 ms.
        for _ in 0..<1600 {
            pair.now += 1
            if !pair.flushToServer().isEmpty { times.append(pair.now - wokeAt) }
        }
        #expect(times == [0, 100, 300, 700, 1500])
        // All copies are the same state: the server applies one.
        #expect(Set(pair.server.instructionsReceived.map(\.newNumber)).count == 1)
        // The answer brings a fresh estimate and the ordinary timers.
        pair.deliver(pair.server.frame(timestampReply: UInt16(truncatingIfNeeded: pair.now - 30)))
        #expect(pair.client.rtt.srtt == 30)
        let later = pair.run(for: 2900)
        // (An acknowledgement of the server's frame may follow; the probe is not repeated.)
        #expect(later.allSatisfy { $0.diff.isEmpty })
    }

    @Test func aDatagramThatWaitedThroughThePauseGivesNoRoundTripSample() throws {
        var pair = try wokenPair(asleepFor: 70_000)
        // Sent by the server before the pause, read from the socket after it: its
        // timestamp reply answers a datagram from 70 s ago, which on the 16-bit clock
        // looks like 4.5 s.
        pair.server.produce([66])
        let stale = pair.server.frame(timestampReply: UInt16(truncatingIfNeeded: pair.now - 70_000))
        pair.deliver(stale)
        #expect(pair.client.rtt.srtt == nil)
        #expect(pair.text.hasSuffix("B"), "its contents count all the same")
        // A reply to what was sent after the wake-up is a sample again.
        pair.now += 40
        pair.server.produce([67])
        pair.deliver(pair.server.frame(timestampReply: UInt16(truncatingIfNeeded: pair.now - 40)))
        #expect(pair.client.rtt.srtt == 40)
    }

    @Test func aShutdownCutOffByAPauseIsStillTold() throws {
        var pair = try Pair()
        pair.connect()
        pair.client.beginShutdown(now: pair.now)
        pair.drain()
        pair.now += 600_000
        pair.server.instructionsReceived = []
        let sent = pair.flushToServer()
        // Not given up the moment the process runs again: the server hears the shutdown.
        #expect(!pair.client.isFinished)
        #expect(sent.contains { $0.newNumber == TransportInstruction.shutdownNumber })
        pair.deliver(pair.server.frame(ackShutdown: true))
        #expect(pair.events.last == .closed(acknowledged: true))
    }

    @Test func aKeyTypedRightAfterWakingUpLeavesAtOnce() throws {
        var pair = try wokenPair(rtt: 400)
        let probe = pair.flushToServer()
        #expect(probe.count == 1)
        pair.now += 3
        let accepted = pair.client.userInput([120], now: pair.now)
        #expect(accepted)
        // Neither the send interval (stale, or unknown) nor the probe holds the key back.
        let sent = pair.run(for: 2)
        #expect(sent.count == 1)
        #expect(pair.server.typed == [120])
    }

    @Test func aPauseWhileOutOfContactDoesNotReportItAgain() throws {
        var pair = try Pair()
        pair.connect()
        pair.run(for: 6000)
        #expect(pair.events.contains(.contactLost))
        pair.events = []
        pair.now += 600_000
        let sent = pair.flushToServer()
        #expect(sent.count == 1)
        pair.run(for: 10_000)
        #expect(pair.events.isEmpty)
        #expect(!pair.client.hasContact)
        pair.deliver(pair.server.frame())
        #expect(pair.events == [.contactRestored])
    }

    @Test func manyWakeUpsWithoutAnAnswerStayBounded() throws {
        var pair = try wokenPair()
        for _ in 0..<100 {
            pair.flushToServer()
            pair.now += 60_000
        }
        pair.server.instructionsReceived = []
        let sent = pair.flushToServer()
        #expect(sent.count == 1)
        // At most 32 unacknowledged states, each probe 8 bytes: one small datagram.
        #expect(try UserMessage(decoding: sent[0].diff).actions.count <= 32)
        pair.deliver(pair.server.frame())
        #expect(pair.client.inputAcked == sent[0].newNumber)
    }

    @Test func aPauseDuringTheResumeHandshakeNudgesAtOnce() throws {
        var pair = try Pair()
        pair.connect()
        let snapshot = pair.client.snapshot(host: "192.0.2.1", port: 60001, key: ScriptedServer.key, createdAt: Date())
        var resumed = try MoshCore(
            resuming: snapshot, cols: 80, rows: 24, config: .forTests, wallClockMilliseconds: 1_700_000_000_000,
            now: 5000)
        let first = resumed.drain()
        #expect(first.datagrams.count == 1)
        // Suspended before the server answered; no probe (there is no screen yet), but
        // the next nudge leaves at once instead of after the rest of its interval.
        resumed.tick(now: 905_000)
        let output = resumed.drain()
        #expect(output.datagrams.count == 1)
        #expect(output.events.isEmpty)
        #expect(resumed.statistics.wakeProbesQueued == 0)
    }

    @Test func reportsLostAndRestoredContact() throws {
        var pair = try Pair()
        pair.connect()
        pair.events = []
        pair.run(for: 4999 - 50)
        #expect(pair.events.isEmpty)
        #expect(pair.client.nextWakeup(now: pair.now).map { $0 <= pair.now + 2 } == true)
        pair.run(for: 2)
        #expect(pair.events == [.contactLost])
        #expect(!pair.client.hasContact)
        pair.run(for: 20_000)
        #expect(pair.events == [.contactLost])
        pair.server.produce(Array("back".utf8))
        pair.deliver(pair.server.frame())
        #expect(pair.events == [.contactLost, .contactRestored])
        #expect(pair.text == "back")
    }

    @Test func networkChangeSendsImmediately() throws {
        var pair = try Pair()
        pair.connect()
        pair.run(for: 500)
        let silence = pair.client.silence(now: pair.now)
        pair.client.networkChanged(now: pair.now)
        let step13 = pair.drain()
        #expect(step13.count == 1)
        // What it sends is the wake probe (the server answers it at once and learns the
        // new address), with the timing state reset; the silence so far still counts.
        let received = pair.server.receive(step13[0])
        let instruction = try #require(received)
        #expect(instruction.newNumber > instruction.oldNumber)
        #expect(try UserMessage(decoding: instruction.diff).actions == [.resize(cols: 80, rows: 24)])
        #expect(pair.client.rtt.srtt == nil)
        #expect(pair.client.statistics.pausesDetected == 0)
        #expect(pair.client.silence(now: pair.now) == silence)
    }

    // MARK: Shutdown

    @Test func shutdownHandshakeInitiatedByTheClient() throws {
        var pair = try Pair()
        pair.connect()
        pair.client.beginShutdown(now: pair.now)
        let sent = pair.drain().compactMap { pair.server.receive($0) }
        #expect(sent.count == 1)
        #expect(sent[0].newNumber == UInt64.max)
        #expect(pair.server.receivedShutdown)
        // Repeated until acknowledged.
        let step14 = pair.run(for: 250)
        #expect(step14.count == 2)
        let step15 = pair.client.userInput([65], now: pair.now)
        #expect(!step15)
        pair.deliver(pair.server.frame(ackShutdown: true))
        #expect(pair.events.last == .closed(acknowledged: true))
        #expect(pair.client.isFinished)
        #expect(pair.client.nextWakeup(now: pair.now) == nil)
        let step16 = pair.run(for: 5000)
        #expect(step16.isEmpty)
    }

    @Test func shutdownTimesOutWithoutAnAnswer() throws {
        var pair = try Pair()
        pair.connect()
        pair.client.beginShutdown(now: pair.now)
        pair.run(for: 2999)
        #expect(!pair.client.isFinished)
        pair.run(for: 2)
        #expect(pair.events.last == .closed(acknowledged: false))
    }

    @Test func shutdownBeforeAnyContactEndsAtOnce() throws {
        var pair = try Pair()
        pair.flushToServer()
        pair.client.beginShutdown(now: pair.now)
        pair.drain()
        #expect(pair.events == [.closed(acknowledged: false)])
    }

    @Test func shutdownInitiatedByTheServer() throws {
        var pair = try Pair()
        pair.connect()
        pair.server.produce(Array("logout\r\n".utf8))
        let goodbye = pair.server.frame(shutdown: true)
        pair.deliver(goodbye)
        // The final output still arrives, and the answer acknowledges the shutdown.
        #expect(pair.text == "logout\r\n")
        #expect(pair.events.last == .remoteClosed)
        let answers = pair.flushToServer()
        #expect(answers.count == 1)
        #expect(answers[0].ackNumber == UInt64.max)
        // A retransmitted shutdown is answered again, without duplicate output or events.
        pair.deliver(pair.server.frame(shutdown: true))
        let step17 = pair.flushToServer()
        #expect(step17.first?.ackNumber == UInt64.max)
        #expect(pair.text == "logout\r\n")
        #expect(pair.events.filter { $0 == .remoteClosed }.count == 1)
    }

    // MARK: Loss, duplication, reordering

    /// Random networks: whatever is lost, duplicated or reordered, the client's terminal must
    /// receive exactly the server's byte log, and the server exactly the typed bytes. This
    /// is the receiver that holds one state (the screen model off): there every byte the
    /// terminal gets is one the server sent. With the model: `HeldScreenTests`.
    @Test(arguments: [1, 2, 3, 4, 5, 6, 7, 8] as [UInt64])
    func convergesOverAnUnreliableNetwork(seed: UInt64) throws {
        let (pair, typed) = try Self.unreliableNetwork(seed: seed, config: .withoutScreenModel) { generator in
            let count = Int.random(in: 1...40, using: &generator)
            return (0..<count).map { _ in UInt8.random(in: 32...126, using: &generator) }
        }
        #expect(pair.hostBytes == pair.server.log, "seed \(seed): host output differs")
        #expect(pair.server.typed == typed, "seed \(seed): input differs")
        #expect(pair.client.hostState == pair.server.newestState)
        #expect(pair.client.statistics.hostDiffsWithUnknownBase > 0)
        #expect(pair.events.first == .connected)
    }

    /// A minute of typing and remote output over a network that loses, duplicates and
    /// reorders, then fifteen quiet seconds. `output` makes what the remote program prints.
    static func unreliableNetwork(
        seed: UInt64, config: MoshCore.Config, screens: Bool = false, output: (inout SeededGenerator) -> [UInt8]
    ) throws -> (pair: Pair, typed: [UInt8]) {
        var generator = SeededGenerator(seed: seed)
        var pair = try Pair(config: config)
        if screens { pair.server.screens = [0: HostScreen(cols: 80, rows: 24)] }
        struct InFlight {
            var at: UInt64
            var toServer: Bool
            var bytes: [UInt8]
        }
        var network: [InFlight] = []
        var typed: [UInt8] = []
        var lastServerSend: UInt64 = 0
        var lastSentState: UInt64 = 0
        var serverOwesAck = false
        let loss = Double(seed % 4) * 0.12 + 0.05
        let chaosUntil: UInt64 = 60_000
        let end: UInt64 = 75_000

        func transmit(_ bytes: [UInt8], toServer: Bool, into network: inout [InFlight], now: UInt64, chaos: Bool) {
            if chaos, Double.random(in: 0..<1, using: &generator) < loss { return }
            let copies = chaos && Double.random(in: 0..<1, using: &generator) < 0.1 ? 2 : 1
            for _ in 0..<copies {
                let delay = chaos ? UInt64.random(in: 1...120, using: &generator) : 5
                network.append(InFlight(at: now + delay, toServer: toServer, bytes: bytes))
            }
        }

        while pair.now < end {
            pair.now += 1
            let chaos = pair.now < chaosUntil

            // The user types, the remote program prints.
            if chaos, Int.random(in: 0..<200, using: &generator) == 0 {
                let keys = (0..<Int.random(in: 1...5, using: &generator)).map { _ in UInt8.random(in: 97...122, using: &generator) }
                typed += keys
                pair.client.userInput(keys, now: pair.now)
            }
            if chaos, Int.random(in: 0..<60, using: &generator) == 0 {
                pair.server.produce(output(&generator))
            }

            // Deliveries that are due, in arrival order.
            let due = network.filter { $0.at <= pair.now }
            network.removeAll { $0.at <= pair.now }
            for packet in due {
                if packet.toServer {
                    let before = pair.server.newestInput
                    pair.server.receive(packet.bytes)
                    if pair.server.newestInput != before { serverOwesAck = true }
                } else {
                    pair.client.receive(packet.bytes, now: pair.now)
                }
            }

            pair.client.tick(now: pair.now)
            for datagram in pair.drain() {
                transmit(datagram, toServer: true, into: &network, now: pair.now, chaos: chaos)
            }

            // The server sends a frame every 20 ms while the client is behind, like stock:
            // sometimes built on the acknowledged state, sometimes on the last state it sent.
            if pair.now - lastServerSend >= 20, pair.server.newestState != pair.server.clientAcked || serverOwesAck {
                if serverOwesAck, pair.server.newestState == pair.server.clientAcked { pair.server.produce([]) }
                serverOwesAck = false
                var base = pair.server.clientAcked
                if lastSentState > base, lastSentState < pair.server.newestState, Bool.random(using: &generator) {
                    base = lastSentState
                }
                lastSentState = pair.server.newestState
                lastServerSend = pair.now
                for datagram in pair.server.frame(from: base) {
                    transmit(datagram, toServer: false, into: &network, now: pair.now, chaos: chaos)
                }
            }
        }
        return (pair, typed)
    }
}
