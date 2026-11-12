import Foundation
import Testing

@testable import MoshKit

/// Resume from a snapshot: nonce safety first, then the resynchronization of both directions.
@Suite struct ResumeTests {
    static let wallClock: UInt64 = 1_800_000_000_000  // some day in 2027, in ms

    /// The sequence number (nonce) of a client datagram.
    static func sequence(of datagram: [UInt8]) -> UInt64 {
        datagram.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }

    func resumed(
        _ snapshot: MoshSessionSnapshot,
        cols: Int = 80,
        rows: Int = 24,
        wallClock: UInt64 = ResumeTests.wallClock,
        now: UInt64 = 0,
        seed: UInt64 = 1
    ) throws -> MoshCore {
        try MoshCore(
            resuming: snapshot, cols: cols, rows: rows, config: .forTests, wallClockMilliseconds: wallClock, now: now,
            random: SeededGenerator(seed: seed))
    }

    func snapshot(of pair: inout Pair) -> MoshSessionSnapshot {
        pair.client.snapshot(host: "192.0.2.1", port: 60001, key: ScriptedServer.key, createdAt: Date(timeIntervalSince1970: 0))
    }

    // MARK: Nonce safety

    @Test func snapshotReservesTheSequenceSpaceBelowItsFloor() throws {
        var pair = try Pair()
        pair.connect()
        let used = pair.client.sequenceForTesting
        let snapshot = self.snapshot(of: &pair)
        #expect(snapshot.sequenceFloor == used + (1 << 40))
        #expect(snapshot.inputAckedState == 1)
        #expect(snapshot.key == Data(ScriptedServer.key))

        // The live session may use everything below the floor…
        pair.client.skipSequencesForTesting(to: snapshot.sequenceFloor - 1)
        pair.client.networkChanged(now: pair.now)
        let last = pair.drain()
        #expect(last.map(Self.sequence) == [snapshot.sequenceFloor - 1])
        // …and then stops for good instead of entering the successor's range.
        pair.client.networkChanged(now: pair.now)
        #expect(pair.drain().isEmpty)
        #expect(pair.events.last == .failed(.sequenceExhausted))
        #expect(pair.client.isFinished)
        pair.run(for: 10_000)
        #expect(pair.client.sequenceForTesting == snapshot.sequenceFloor)
    }

    @Test func aLaterSnapshotDoesNotRaiseTheLimit() throws {
        var pair = try Pair()
        pair.connect()
        let first = self.snapshot(of: &pair)
        pair.run(for: 10_000)
        let second = self.snapshot(of: &pair)
        #expect(second.sequenceFloor > first.sequenceFloor)
        pair.client.skipSequencesForTesting(to: first.sequenceFloor)
        pair.client.networkChanged(now: pair.now)
        #expect(pair.drain().isEmpty)
        #expect(pair.events.last == .failed(.sequenceExhausted))
    }

    @Test func resumeStartsAboveTheFloorAndInTheClockRange() throws {
        var pair = try Pair()
        pair.connect()
        let snapshot = self.snapshot(of: &pair)
        let core = try self.resumed(snapshot)
        let clockBase = Self.wallClock << 20
        #expect(core.sequenceForTesting >= clockBase)
        #expect(core.sequenceForTesting < clockBase + (1 << 20))
        #expect(core.sequenceForTesting >= snapshot.sequenceFloor)
        #expect(core.sequenceForTesting < DatagramCodec.maxSequence / 2)

        // A wall clock that went back to 1970 (or is garbage) still cannot go below the floor.
        for clock in [UInt64(0), 5, UInt64.max] {
            let behind = try self.resumed(snapshot, wallClock: clock)
            #expect(behind.sequenceForTesting >= snapshot.sequenceFloor)
            #expect(behind.sequenceForTesting < snapshot.sequenceFloor + (1 << 20))
        }
    }

    /// The scenario that must never produce a repeated nonce: a snapshot is taken early, the
    /// session goes on, and then several processes resume from that stale snapshot, and from
    /// each other's snapshots.
    @Test func noNonceIsEverReusedAcrossStaleAndRepeatedResumes() throws {
        var seen = Set<UInt64>()
        var total = 0
        func record(_ datagrams: [[UInt8]]) {
            for datagram in datagrams {
                // Client datagrams only: the direction bit is clear.
                #expect(datagram[0] & 0x80 == 0)
                seen.insert(Self.sequence(of: datagram))
                total += 1
            }
        }
        func exercise(_ core: inout MoshCore, from start: UInt64, sends: Int) {
            var now = start
            for i in 0..<sends {
                now += 37
                core.userInput([UInt8(truncatingIfNeeded: i)], now: now)
                core.networkChanged(now: now)
                now += 300
                core.tick(now: now)
                record(core.drain().datagrams)
            }
        }

        var original = try MoshCore(key: ScriptedServer.key, cols: 80, rows: 24, config: .forTests, now: 0)
        exercise(&original, from: 0, sends: 20)
        let stale = original.snapshot(host: "192.0.2.1", port: 1, key: ScriptedServer.key, createdAt: Date())
        // The original keeps running long after the snapshot.
        exercise(&original, from: 10_000, sends: 500)
        let originalMax = seen.max() ?? 0
        #expect(originalMax < stale.sequenceFloor)

        // Three processes resume from the same stale snapshot, at different times.
        var first = try self.resumed(stale, wallClock: Self.wallClock, seed: 1)
        exercise(&first, from: 0, sends: 300)
        var second = try self.resumed(stale, wallClock: Self.wallClock + 1, seed: 1)
        exercise(&second, from: 0, sends: 300)
        var third = try self.resumed(stale, wallClock: Self.wallClock + 86_400_000, seed: 1)
        exercise(&third, from: 0, sends: 300)

        // A chain: resume from the snapshot of a resumed session, right away (same clock).
        let chained = first.snapshot(host: "192.0.2.1", port: 1, key: ScriptedServer.key, createdAt: Date())
        var fourth = try self.resumed(chained, wallClock: Self.wallClock, seed: 2)
        exercise(&fourth, from: 0, sends: 300)
        // And with a clock that jumped back ten years in between.
        var fifth = try self.resumed(chained, wallClock: Self.wallClock - 315_000_000_000, seed: 3)
        exercise(&fifth, from: 0, sends: 300)
        // The stale snapshot again, with the clock far in the past: starts at its floor, which
        // only the original could have reached (and it refuses to).
        var sixth = try self.resumed(stale, wallClock: 1000, seed: 4)
        exercise(&sixth, from: 0, sends: 300)

        #expect(total > 2000)
        #expect(seen.count == total, "a (key, nonce) pair was used twice")
        #expect(seen.filter { $0 > originalMax }.min().map { $0 >= stale.sequenceFloor } == true)
    }

    @Test func resumeRefusesUnusableSnapshots() throws {
        var pair = try Pair()
        pair.connect()
        let good = self.snapshot(of: &pair)

        var wrongVersion = good
        wrongVersion.version = 99
        #expect(throws: MoshCore.Failure.invalidSnapshot) { try self.resumed(wrongVersion) }
        var badKey = good
        badKey.key = Data([1, 2, 3])
        #expect(throws: MoshCore.Failure.invalidKey) { try self.resumed(badKey) }
        // No room left in the sequence space: refuse instead of risking a wrap.
        var exhausted = good
        exhausted.sequenceFloor = 1 << 62
        #expect(throws: MoshCore.Failure.sequenceExhausted) { try self.resumed(exhausted) }
        exhausted.sequenceFloor = UInt64.max
        #expect(throws: MoshCore.Failure.sequenceExhausted) { try self.resumed(exhausted) }
    }

    // MARK: Resynchronization

    /// Delivers everything both sides have to say for a while.
    func converse(_ client: inout MoshCore, _ server: inout ScriptedServer, from start: UInt64, for duration: UInt64) -> (output: [UInt8], events: [MoshCore.Event]) {
        var output: [UInt8] = []
        var events: [MoshCore.Event] = []
        var sentState = server.newestState
        var sentInput = server.newestInput
        for now in start..<(start + duration) {
            client.tick(now: now)
            let drained = client.drain()
            output += drained.hostBytes
            events += drained.events
            for datagram in drained.datagrams { server.receive(datagram) }
            // The server answers when it has something new (state or acknowledgement), and
            // sends a heartbeat every 3 s.
            let heartbeat = (now - start) % 3000 == 2999
            if server.newestState != sentState || server.newestInput != sentInput || heartbeat {
                if server.newestState == sentState { server.produce([]) }
                sentState = server.newestState
                sentInput = server.newestInput
                for datagram in server.frame() { client.receive(datagram, now: now) }
                let answered = client.drain()
                output += answered.hostBytes
                events += answered.events
                for datagram in answered.datagrams { server.receive(datagram) }
            }
        }
        #expect(!server.aborted)
        return (output, events)
    }

    @Test func resumeWithAFreshSnapshotRepaintsAndKeepsTypedInput() throws {
        var pair = try Pair()
        pair.connect()
        pair.client.userInput(Array("before".utf8), now: pair.now)
        pair.run(for: 300)
        pair.server.produce(Array("old screen".utf8))
        pair.deliver(pair.server.frame())
        pair.run(for: 100)
        let snapshot = self.snapshot(of: &pair)
        var server = pair.server
        // The first process is gone; nothing of its terminal survives.

        var client = try self.resumed(snapshot)
        #expect(!client.receiverSynced)
        #expect(!client.inputSynced)
        // Typed before the server answered: held back, not lost and not sent on a guessed base.
        client.userInput(Array("after".utf8), now: 0)
        let first = client.drain().datagrams
        #expect(first.count == 1)
        let received = server.receive(first[0])
        let nudge = try #require(received)
        #expect(nudge.oldNumber == snapshot.inputAckedState)
        // The one number that is safe whatever the server holds (rule P-6).
        #expect(nudge.newNumber == snapshot.inputAckedState + 1)
        #expect(try UserMessage(decoding: nudge.diff).actions == [.resize(cols: 80, rows: 25)])

        let result = self.converse(&client, &server, from: 1, for: 4000)
        #expect(result.events.first == .connected)
        #expect(client.receiverSynced)
        #expect(client.inputSynced)
        // Only the repaint for the wanted size reaches the terminal.
        let text = String(decoding: result.output, as: UTF8.self)
        #expect(text.contains("<repaint 80x24>"))
        #expect(!text.contains("<repaint 80x25>"))
        #expect(!text.contains("old screen"))
        #expect(server.size == (80, 24))
        #expect(server.typed == Array("beforeafter".utf8))
        #expect(client.hostState == server.newestState)

        // From here on it is an ordinary session.
        server.produce(Array("new output".utf8))
        client.userInput(Array("!".utf8), now: 5000)
        let later = self.converse(&client, &server, from: 5000, for: 1000)
        #expect(String(decoding: later.output, as: UTF8.self) == "new output")
        #expect(server.typed == Array("beforeafter!".utf8))
    }

    /// What stock mosh-server does on the wire (trace of 2026-11-11): the repaint for the
    /// nudge size, 50 ms later a frame with only the echo acknowledgement of the nudge, and
    /// then the repaint for the real size, still built on the first of them.
    @Test func theRepaintForTheRealSizeIsTakenAlthoughAnEmptyFrameCameBetween() throws {
        var pair = try Pair()
        pair.connect()
        pair.server.produce(Array("old screen".utf8))
        pair.deliver(pair.server.frame())
        pair.run(for: 100)
        let snapshot = self.snapshot(of: &pair)
        var server = pair.server
        var client = try self.resumed(snapshot)
        var output: [UInt8] = []
        func exchange(_ frames: [[UInt8]], now: UInt64) {
            for datagram in client.drain().datagrams { server.receive(datagram) }
            for datagram in frames { client.receive(datagram, now: now) }
            let drained = client.drain()
            output += drained.hostBytes
            for datagram in drained.datagrams { server.receive(datagram) }
        }
        // The nudge reaches the server; its repaint (80x25) is adopted, not shown.
        exchange([], now: 0)
        #expect(server.size == (80, 25))
        let adopted = server.newestState
        exchange(server.frame(), now: 30)
        #expect(client.receiverSynced)
        #expect(client.hostState == adopted)
        #expect(output.isEmpty)
        // The real size is on its way (the exchange above delivered it); meanwhile the
        // echo acknowledgement of the nudge arrives, a state of its own on the adopted one.
        #expect(server.size == (80, 24))
        let repaintState = server.newestState
        var echoAck = TransportInstruction()
        echoAck.oldNumber = adopted
        echoAck.newNumber = repaintState + 1
        echoAck.ackNumber = server.newestInput
        echoAck.diff = HostMessage(operations: [.echoAck(server.newestInput)]).encoded()
        exchange(server.datagrams(for: echoAck), now: 80)
        #expect(client.hostState == repaintState + 1)
        // The repaint for 80x24, built on the adopted state, which we just left.
        server.newestState = repaintState + 2
        server.states[server.newestState] = server.log.count
        server.sizeAtState[server.newestState] = server.size
        exchange(server.frame(from: adopted), now: 110)
        #expect(String(decoding: output, as: UTF8.self).contains("<repaint 80x24>"))
        #expect(client.hostState == server.newestState)
        #expect(client.statistics.hostDiffsWithUnknownBase == 0)

        // Only that one: a later size-changing diff on a state we do not hold is refused
        // as ever (rule S-3).
        var stray = TransportInstruction()
        stray.oldNumber = adopted - 1
        stray.newNumber = server.newestState + 5
        stray.ackNumber = server.newestInput
        stray.throwawayNumber = adopted - 1
        stray.diff = HostMessage(operations: [.resize(cols: 100, rows: 30), .hostBytes(Array("<repaint 100x30>".utf8))]).encoded()
        exchange(server.datagrams(for: stray), now: 200)
        #expect(!String(decoding: output, as: UTF8.self).contains("100x30"))
        #expect(client.statistics.hostDiffsWithUnknownBase == 1)
    }

    @Test func resumeWithAStaleSnapshotRebasesOnTheServersState() throws {
        var pair = try Pair()
        pair.connect()
        let stale = self.snapshot(of: &pair)
        // The session goes on: the server forgets the input state the snapshot names, and its
        // screen moves on.
        for word in ["one", "two", "three"] {
            pair.client.userInput(Array(word.utf8), now: pair.now)
            pair.run(for: 300)
            pair.server.produce(Array("echo \(word) ".utf8))
            pair.deliver(pair.server.frame())
            pair.run(for: 300)
        }
        var server = pair.server
        #expect(server.inputStates[stale.inputAckedState] == nil)
        #expect(server.newestInput > stale.inputAckedState)

        var client = try self.resumed(stale, cols: 100, rows: 30)
        client.userInput(Array("X".utf8), now: 0)
        let result = self.converse(&client, &server, from: 1, for: 8000)
        let text = String(decoding: result.output, as: UTF8.self)
        #expect(client.receiverSynced)
        #expect(text.hasPrefix("<repaint 100x30>") || text.contains("<repaint 100x30>"))
        #expect(!text.contains("echo one"))
        #expect(server.size == (100, 30))
        // Everything typed before and after arrives exactly once, in order.
        #expect(server.typed == Array("onetwothreeX".utf8))
        #expect(client.inputAcked == server.newestInput)
        #expect(client.hostState == server.newestState)
    }

    /// The process before us sent input after the snapshot was stored (a keystroke or a
    /// size change just before iOS suspended it), and the server still holds the snapshot's
    /// state as well. A first state built on the snapshot's and numbered above everything
    /// made stock mosh-server abort (rule P-6; every cold start of the app, 2026-11-12).
    @Test(arguments: [1, 2, 3])
    func resumeWhenTheServerHoldsInputNewerThanTheSnapshot(laterStates: Int) throws {
        var pair = try Pair()
        pair.connect()
        let snapshot = self.snapshot(of: &pair)
        // The server gets the states but the old process never hears of it, so it never
        // tells the server to forget the snapshot's state.
        for index in 0..<laterStates {
            pair.client.userInput([UInt8(ascii: "a") + UInt8(index)], now: pair.now)
            pair.run(for: 300)
        }
        var server = pair.server
        #expect(server.inputStates[snapshot.inputAckedState] != nil)
        #expect(server.newestInput == snapshot.inputAckedState + UInt64(laterStates))

        var client = try self.resumed(snapshot, cols: 100, rows: 30)
        client.userInput(Array("X".utf8), now: 0)
        let result = self.converse(&client, &server, from: 1, for: 8000)
        #expect(!server.aborted)
        #expect(client.receiverSynced)
        #expect(String(decoding: result.output, as: UTF8.self).contains("<repaint 100x30>"))
        #expect(server.size == (100, 30))
        #expect(server.typed == Array("abc".utf8.prefix(laterStates)) + Array("X".utf8))
        #expect(client.inputAcked == server.newestInput)
        #expect(client.hostState == server.newestState)
    }

    /// The server's first word names the number of our first state, but it is the old
    /// process's state of that number: our nudge was not applied. The next nudge follows
    /// soon, not after the 1.5 s between nudges.
    @Test func aDoubtfulAcknowledgementIsFollowedByANudgeSoon() throws {
        var pair = try Pair()
        pair.connect()
        let snapshot = self.snapshot(of: &pair)
        pair.client.userInput(Array("a".utf8), now: pair.now)
        pair.run(for: 30)
        var server = pair.server

        var client = try self.resumed(snapshot, cols: 100, rows: 30)
        client.tick(now: 0)
        for datagram in client.drain().datagrams { server.receive(datagram) }
        let resizesBefore = server.resizes.count
        #expect(server.newestInput == snapshot.inputAckedState + 1)
        // The server says what it holds (here at once; an idle stock server at its heartbeat).
        server.produce([])
        for datagram in server.frame() { client.receive(datagram, now: 20) }
        #expect(client.inputSynced)
        #expect(!client.receiverSynced)
        var nudgedAt: UInt64?
        for now in UInt64(20)..<1000 where nudgedAt == nil {
            client.tick(now: now)
            for datagram in client.drain().datagrams { server.receive(datagram) }
            if server.resizes.count > resizesBefore { nudgedAt = now }
        }
        #expect(nudgedAt == 320)
        #expect(!server.aborted)
    }

    @Test func withoutAScreenOnlyAFreshRepaintIsAccepted() throws {
        var pair = try Pair()
        pair.connect()
        pair.server.produce(Array("screen".utf8))
        pair.deliver(pair.server.frame())
        pair.run(for: 50)
        let snapshot = self.snapshot(of: &pair)
        var server = pair.server
        var client = try self.resumed(snapshot)
        _ = client.drain()

        // An ordinary diff: its base is a screen we no longer have.
        server.produce(Array("more".utf8))
        for datagram in server.frame() { client.receive(datagram, now: 10) }
        #expect(client.drain().hostBytes.isEmpty)
        #expect(!client.receiverSynced)

        // A repaint that was made before the server saw this process (for example one the
        // previous process had asked for): it may be older than what the server believes we
        // hold, so it is not a safe starting point.
        server.size = (80, 25)
        server.produce(Array("<stale repaint>".utf8))
        for datagram in server.frame() { client.receive(datagram, now: 20) }
        #expect(client.drain().hostBytes.isEmpty)
        #expect(!client.receiverSynced)
        #expect(client.hostState == snapshot.hostState)

        // Our own nudge arrives; the answer is accepted.
        let result = self.converse(&client, &server, from: 30, for: 4000)
        #expect(client.receiverSynced)
        #expect(String(decoding: result.output, as: UTF8.self).contains("<repaint 80x24>"))
    }

    @Test func nudgesAlternateUntilARepaintArrives() throws {
        var pair = try Pair()
        pair.connect()
        let snapshot = self.snapshot(of: &pair)
        var client = try self.resumed(snapshot, cols: 90, rows: 20)
        var observer = pair.server
        // The server is heard (the following nudges need to know its input state, rule
        // P-6), but no repaint arrives.
        var acknowledging = pair.server
        acknowledging.produce([])
        let acknowledgement = acknowledging.frame()
        var sizes: [[Int]] = []
        for now in UInt64(0)..<4000 {
            if now == 10 { for datagram in acknowledgement { client.receive(datagram, now: now) } }
            client.tick(now: now)
            for datagram in client.drain().datagrams {
                guard let instruction = observer.receive(datagram),
                    let message = try? UserMessage(decoding: instruction.diff)
                else { continue }
                for case .resize(let cols, let rows) in message.actions where sizes.last != [cols, rows] {
                    sizes.append([cols, rows])
                }
            }
        }
        // Both differ from the wanted 90x20 and from each other, so one of them changes the
        // server's size whatever it was.
        #expect(sizes.prefix(3) == [[90, 21], [91, 21], [90, 21]])
        // A resize by the app while waiting only changes the target.
        client.resize(cols: 120, rows: 40, now: 4000)
        #expect(client.cols == 120)
    }

    /// A process that was just started often loses its first datagram (the radio or a
    /// tunnel is still waking up). Until the server is heard, the handshake is repeated
    /// quickly, as after a wake-up (rule T-11), not after the 1 s of an unknown round trip.
    @Test func theFirstDatagramIsRepeatedQuicklyUntilTheServerIsHeard() throws {
        var pair = try Pair()
        pair.connect()
        let snapshot = self.snapshot(of: &pair)
        var config = MoshCore.Config()
        var client = try MoshCore(
            resuming: snapshot, cols: 80, rows: 24, config: config, wallClockMilliseconds: Self.wallClock, now: 0,
            random: SeededGenerator(seed: 1))
        var sentAt: [UInt64] = []
        for now in UInt64(0)..<1000 {
            client.tick(now: now)
            if !client.drain().datagrams.isEmpty { sentAt.append(now) }
        }
        #expect(sentAt == [0, 100, 300, 700])

        // Without the wake-up handling: as before.
        config.wakeHandling = false
        client = try MoshCore(
            resuming: snapshot, cols: 80, rows: 24, config: config, wallClockMilliseconds: Self.wallClock, now: 0,
            random: SeededGenerator(seed: 1))
        sentAt = []
        for now in UInt64(0)..<1000 {
            client.tick(now: now)
            if !client.drain().datagrams.isEmpty { sentAt.append(now) }
        }
        #expect(sentAt == [0])
    }

    @Test func snapshotCarriesTheSessionState() throws {
        var pair = try Pair(cols: 132, rows: 50)
        pair.connect()
        pair.server.produce(Array("x".utf8))
        pair.deliver(pair.server.frame())
        let snapshot = self.snapshot(of: &pair)
        #expect(snapshot.version == MoshSessionSnapshot.currentVersion)
        #expect(snapshot.host == "192.0.2.1")
        #expect(snapshot.port == 60001)
        #expect(snapshot.hostState == pair.server.newestState)
        #expect(snapshot.inputAckedState == pair.server.newestInput)
        #expect(snapshot.cols == 132)
        #expect(snapshot.rows == 50)
    }
}
