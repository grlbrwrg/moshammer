import Foundation
import TerminalCore
import Testing

@testable import MoshKit

/// Local echo prediction (ADR 0020) against the terminal engine of the app: the guesses are
/// drawn and taken back with `HostScreenDiff`, so the engine has to end, and at every
/// moment be, where the Mosh client believes it is.
///
/// A client state machine talks to a small scripted server over a link with a fixed delay.
/// Behind the server a line editor echoes what is typed (or does not: a password prompt).
/// The reference engine gets what that program printed and nothing else; the driven engine
/// gets what the client hands to the terminal.
@Suite struct MoshPredictionEngineTests {
    typealias Generator = MoshScreenEngineTests.Generator

    /// The server half, as far as this test needs it: states are screens, a frame is our
    /// own diff between two of them (as in `MoshScreenEngineTests`), and the echo
    /// acknowledgement names an input state 50 ms after its keys were passed on.
    struct Server {
        static let key = [UInt8](0x20...0x2f)
        let codec = try! DatagramCodec(key: Server.key)
        var sequence: UInt64 = 0
        var fragmentID: UInt64 = 1
        var assembler = FragmentAssembler()
        var screens: [UInt64: HostScreen] = [0: HostScreen(cols: 80, rows: 24)]
        var newest: UInt64 = 0
        var clientAcked: UInt64 = 0
        var inputs: [UInt64: [UInt8]] = [0: []]
        var newestInput: UInt64 = 0
        var echoAcknowledged: UInt64 = 0

        /// Takes a client datagram; returns the keys that are new.
        mutating func receive(_ datagram: [UInt8]) -> [UInt8] {
            guard let packet = try? self.codec.open(datagram, from: .toServer),
                let fragment = Fragment(decoding: packet.payload), let compressed = self.assembler.add(fragment),
                let raw = try? Zlib.decompress(compressed, maxOutput: 1 << 24),
                let instruction = try? TransportInstruction(decoding: raw)
            else { return [] }
            if self.screens[instruction.ackNumber] != nil { self.clientAcked = max(self.clientAcked, instruction.ackNumber) }
            guard self.inputs[instruction.newNumber] == nil, let base = self.inputs[instruction.oldNumber],
                let message = try? UserMessage(decoding: instruction.diff)
            else { return [] }
            var keys = base
            for case .keys(let bytes) in message.actions { keys += bytes }
            self.inputs[instruction.newNumber] = keys
            guard instruction.newNumber > self.newestInput else { return [] }
            let known = self.inputs[self.newestInput]!.count
            self.newestInput = instruction.newNumber
            self.inputs = self.inputs.filter { $0.key >= instruction.throwawayNumber }
            return Array(keys[known...])
        }

        mutating func produce(_ bytes: [UInt8]) {
            var screen = self.screens[self.newest]!
            precondition(screen.apply(bytes))
            self.newest += 1
            self.screens[self.newest] = screen
        }

        mutating func frame(now: UInt64, roundTrip: UInt64) -> [[UInt8]] {
            var instruction = TransportInstruction()
            instruction.oldNumber = self.clientAcked
            instruction.newNumber = self.newest
            instruction.ackNumber = self.newestInput
            instruction.throwawayNumber = self.clientAcked
            var operations: [HostOperation] = []
            let bytes = HostScreenDiff.bytes(from: self.screens[self.clientAcked]!, to: self.screens[self.newest]!)
            if !bytes.isEmpty { operations.append(.hostBytes(bytes)) }
            operations.append(.echoAck(self.echoAcknowledged))
            instruction.diff = HostMessage(operations: operations).encoded()
            self.screens = self.screens.filter { $0.key >= self.clientAcked }
            let fragments = Fragment.split(Zlib.compress(instruction.encoded()), id: self.fragmentID, maxContents: 1200)!
            self.fragmentID += 1
            return fragments.map { fragment in
                let packet = MoshPacket(
                    sequence: self.sequence, timestamp: 0, timestampReply: UInt16(truncatingIfNeeded: now &- roundTrip),
                    payload: fragment.encoded())
                self.sequence += 1
                return try! self.codec.seal(direction: .toClient, packet: packet)
            }
        }
    }

    /// The remote program: a prompt and a line that is typed at its end.
    struct Shell {
        var length = 0
        var widths: [Int] = []
        var echo = true
        var prompt = "$ "
        var promptWidth = 2

        mutating func take(_ keys: [UInt8], _ generator: inout Generator) -> String {
            var out = ""
            for scalar in String(decoding: keys, as: UTF8.self).unicodeScalars {
                switch scalar.value {
                case 0x0d:
                    out += "\r\n"
                    self.widths = []
                    switch Int.random(in: 0..<8, using: &generator) {
                    case 0:
                        self.echo = false
                        self.prompt = "Password: "
                        self.promptWidth = 10
                    case 1:
                        self.echo = true
                        self.prompt = "\u{1b}[0;1;32mdev\u{1b}[0m:\u{1b}[0;34m~/src\u{1b}[0m$ "
                        self.promptWidth = 11
                        out += "\u{1b}[0;33mwarning\u{1b}[0m: something\r\n"
                    default:
                        self.echo = true
                        self.prompt = "$ "
                        self.promptWidth = 2
                        for index in 0..<Int.random(in: 0...4, using: &generator) { out += "file\(index).txt  漢字\r\n" }
                    }
                    out += self.prompt
                case 0x7f:
                    guard self.echo, let width = self.widths.popLast() else { break }
                    out += String(repeating: "\u{8}", count: width) + "\u{1b}[K"
                default:
                    guard self.echo, scalar.value >= 0x20 else { break }
                    let width = CharacterWidth.width(scalar.value)
                    // One row only, and never the last column.
                    guard self.promptWidth + self.widths.reduce(0, +) + width < 79 else { break }
                    self.widths.append(width)
                    out.unicodeScalars.append(scalar)
                }
            }
            return out
        }
    }

    static func keys(_ generator: inout Generator) -> [UInt8] {
        switch Int.random(in: 0..<60, using: &generator) {
        case 0...3: return Array(["漢", "字", "é", "✓"][Int.random(in: 0..<4, using: &generator)].utf8)
        case 4...10: return [0x7f]
        case 11, 14, 15: return [0x0d]
        case 12: return Array("make test".utf8)
        case 13: return [0x09]
        default:
            let letters = Array("abcdefgh ijklm-/.")
            return Array(String(letters[Int.random(in: 0..<letters.count, using: &generator)]).utf8)
        }
    }

    /// Long and CPU-bound. It gives way regularly and its cases run one after the other,
    /// so that tests with deadlines running beside it are not starved (they timed out in CI).
    @Test(.serialized, arguments: [(1, 30), (2, 60), (3, 60), (4, 150), (5, 150), (6, 5)] as [(UInt64, UInt64)])
    func theEngineEndsWhereAnEngineFedTheServersOutputIs(seed: UInt64, delay: UInt64) async throws {
        var generator = Generator(state: seed &* 104_729)
        var config = MoshCore.Config()
        config.chaffMax = 0
        config.prediction = seed % 3 == 0 ? .adaptive : .always
        var client = try MoshCore(key: Server.key, cols: 80, rows: 24, config: config, now: 0)
        var server = Server()
        var shell = Shell()
        let reference = try MoshScreenEngineTests.engine(cols: 80, rows: 24)
        let driven = try MoshScreenEngineTests.engine(cols: 80, rows: 24)
        var toServer: [(at: UInt64, bytes: [UInt8])] = []
        var toClient: [(at: UInt64, bytes: [UInt8])] = []
        var echoAcks: [(state: UInt64, at: UInt64)] = []
        var lastFrame: UInt64 = 0
        var owes = true
        var now: UInt64 = 0
        let typingUntil: UInt64 = 25_000
        let end: UInt64 = 28_000
        var checks = 0

        func printed(_ text: String, _ server: inout Server) {
            guard !text.isEmpty else { return }
            server.produce(Array(text.utf8))
            reference.feed(text)
        }
        printed(shell.prompt, &server)

        while now < end {
            now += 1
            if now % 32 == 0 { await Task.yield() }
            if now < typingUntil, Int.random(in: 0..<100, using: &generator) == 0 {
                client.userInput(Self.keys(&generator), now: now)
            }
            while let first = toServer.first, first.at <= now {
                toServer.removeFirst()
                let keys = server.receive(first.bytes)
                if !keys.isEmpty {
                    printed(shell.take(keys, &generator), &server)
                    echoAcks.append((server.newestInput, now + 50))
                    owes = true
                }
            }
            while let first = toClient.first, first.at <= now {
                toClient.removeFirst()
                client.receive(first.bytes, now: now)
            }
            while let first = echoAcks.first, first.at <= now {
                echoAcks.removeFirst()
                server.echoAcknowledged = first.state
                owes = true
            }
            client.tick(now: now)
            let output = client.drain()
            for datagram in output.datagrams { toServer.append((now + delay, datagram)) }
            if !output.hostBytes.isEmpty {
                driven.feed(Data(output.hostBytes))
                // Now and then: the engine shows the screen the client believes it shows,
                // guesses and all (an engine that is painted that screen from nothing).
                if Int.random(in: 0..<8, using: &generator) == 0, let displayed = client.displayedScreen {
                    let painted = try MoshScreenEngineTests.engine(cols: 80, rows: 24)
                    painted.feed(Data(HostScreenDiff.bytes(from: HostScreen(cols: 80, rows: 24), to: displayed, repaint: true)))
                    let a = try MoshScreenEngineTests.seen(driven)
                    let b = try MoshScreenEngineTests.seen(painted)
                    checks += 1
                    if a.rows != b.rows || a.cursor != b.cursor {
                        Issue.record("seed \(seed) at \(now): the engine is not where the client thinks\n\(MoshScreenEngineTests.describe(a, b))")
                        return
                    }
                }
            }
            if now - lastFrame >= max(20, delay), server.newest != server.clientAcked || owes {
                if owes, server.newest == server.clientAcked { server.produce([]) }
                owes = false
                lastFrame = now
                for datagram in server.frame(now: now, roundTrip: 2 * delay) { toClient.append((now + delay, datagram)) }
            }
        }

        let statistics = client.statistics
        #expect(client.hostState == server.newest)
        #expect(client.displayedScreen == client.confirmedScreen, "guesses are left")
        #expect(statistics.hostDiffsRepainted == 0)
        #expect(statistics.hostDiffsNotModelled == 0)
        #expect(statistics.prediction.guessesMade > 100)
        if delay >= 30 {
            #expect(statistics.prediction.guessesShown > 30, "\(statistics.prediction)")
            #expect(statistics.prediction.guessesConfirmed > 30, "\(statistics.prediction)")
            #expect(checks > 5)
        } else if config.prediction == .adaptive {
            // A fast link: nothing was drawn that the server did not send.
            #expect(statistics.prediction.guessesShown == 0)
            #expect(statistics.predictionUpdates == 0)
        }
        let a = try MoshScreenEngineTests.seen(driven)
        let b = try MoshScreenEngineTests.seen(reference)
        #expect(a == b, Comment(rawValue: "seed \(seed), \(delay) ms each way\n\(MoshScreenEngineTests.describe(a, b))"))
    }

    /// Underlined guesses, wide characters and text that is moved by typing inside it: the
    /// engine shows the client's screen with the guesses, and the server's without.
    @Test func guessesAreDrawnAndTakenBackInTheEngine() throws {
        var config = MoshCore.Config()
        config.chaffMax = 0
        config.prediction = .always
        var client = try MoshCore(key: Server.key, cols: 80, rows: 24, config: config, now: 0)
        var server = Server()
        let reference = try MoshScreenEngineTests.engine(cols: 80, rows: 24)
        let driven = try MoshScreenEngineTests.engine(cols: 80, rows: 24)
        var now: UInt64 = 0

        // A very slow link (underlines), no loss; every step is taken by hand.
        func exchange(_ client: inout MoshCore, _ server: inout Server, printing text: String = "") -> [UInt8] {
            // Long enough for the sender's pacing to let everything typed go out.
            now += 260
            client.tick(now: now)
            var output = client.drain()
            var keys: [UInt8] = []
            for datagram in output.datagrams { keys += server.receive(datagram) }
            driven.feed(Data(output.hostBytes))
            if !text.isEmpty {
                server.produce(Array(text.utf8))
                reference.feed(text)
            } else {
                server.produce([])
            }
            server.echoAcknowledged = server.newestInput
            for datagram in server.frame(now: now, roundTrip: 400) { client.receive(datagram, now: now) }
            output = client.drain()
            driven.feed(Data(output.hostBytes))
            for datagram in output.datagrams { _ = server.receive(datagram) }
            return keys
        }
        func type(_ text: String, _ client: inout MoshCore) {
            now += 1
            client.userInput(Array(text.utf8), now: now)
            driven.feed(Data(client.drain().hostBytes))
        }
        func drivenShows(_ screen: HostScreen) throws -> Bool {
            let painted = try MoshScreenEngineTests.engine(cols: 80, rows: 24)
            painted.feed(Data(HostScreenDiff.bytes(from: HostScreen(cols: 80, rows: 24), to: screen, repaint: true)))
            let a = try MoshScreenEngineTests.seen(driven)
            let b = try MoshScreenEngineTests.seen(painted)
            if a.rows != b.rows || a.cursor != b.cursor { Issue.record(Comment(rawValue: MoshScreenEngineTests.describe(a, b))) }
            return a.rows == b.rows && a.cursor == b.cursor
        }

        _ = exchange(&client, &server, printing: "\u{1b}[0;32m$\u{1b}[0m ")
        type("e", &client)
        _ = exchange(&client, &server, printing: "e")
        // The epoch is confirmed: what follows is drawn at once, underlined.
        type("cho 漢字 ok", &client)
        let withGuesses = try #require(client.displayedScreen)
        #expect(withGuesses.text[0] == "$ echo 漢字 ok")
        #expect(withGuesses.lines[0].cells[3].style.attributes & HostScreen.Style.underline != 0)
        #expect(try drivenShows(withGuesses))
        let row = try MoshScreenEngineTests.seen(driven).rows[0]
        #expect(row.cells[3].underline != .none)
        #expect(row.cells[2].underline == .none)
        // Inside the text, and a backspace over a wide character.
        type("\u{1b}[D\u{1b}[D", &client)
        type("\u{7f}", &client)
        type("\u{7f}", &client)
        type("X", &client)
        let edited = try #require(client.displayedScreen)
        #expect(edited.text[0] == "$ echo 漢Xok")
        #expect(edited.cursorX == 10)
        #expect(try drivenShows(edited))
        // The server's echo: what a line editor prints for all of that.
        _ = exchange(&client, &server, printing: "cho 漢字 ok\u{1b}[1;10HXok\u{1b}[K\u{1b}[1;11H")
        #expect(client.displayedScreen == client.confirmedScreen)
        #expect(client.statistics.prediction.guessesWrong == 0)
        #expect(client.statistics.hostDiffsRepainted == 0)
        let a = try MoshScreenEngineTests.seen(driven)
        let b = try MoshScreenEngineTests.seen(reference)
        #expect(a == b, Comment(rawValue: MoshScreenEngineTests.describe(a, b)))
        #expect(a.rows[0].cells[3].underline == .none)
    }
}
