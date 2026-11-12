import Foundation

@testable import MoshKit

func hex(_ text: String) -> [UInt8] {
    var bytes = [UInt8]()
    var high: UInt8?
    for character in text.utf8 {
        let value: UInt8
        switch character {
        case 0x30...0x39: value = character - 0x30
        case 0x41...0x46: value = character - 0x41 + 10
        case 0x61...0x66: value = character - 0x61 + 10
        default: continue
        }
        if let h = high {
            bytes.append(h << 4 | value)
            high = nil
        } else {
            high = value
        }
    }
    return bytes
}

func hexString(_ bytes: [UInt8]) -> String {
    bytes.map { byte in
        let text = String(byte, radix: 16, uppercase: true)
        return byte < 16 ? "0" + text : text
    }.joined()
}

/// A small deterministic generator (SplitMix64) so that randomized tests are reproducible.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        self.state &+= 0x9e37_79b9_7f4a_7c15
        var z = self.state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }
}

/// A scripted Mosh server for the state machine tests: the server half of SSP, built from the
/// same wire layer with the opposite direction bit.
///
/// Its "screen" is an append-only byte log, and the diff from state A to state B is the bytes
/// appended in between. A client that applies a diff to the wrong base, twice, or out of order
/// therefore ends up with a byte stream that differs from the log: exactly what the tests
/// compare.
struct ScriptedServer {
    static let key = [UInt8](0x10...0x1f)

    let codec: DatagramCodec
    var sequence: UInt64 = 0
    var fragmentID: UInt64 = 1
    var assembler = FragmentAssembler()
    var replay = ReplayWindow()

    // Host output states: number -> length of the log at that state.
    var log: [UInt8] = []
    var states: [UInt64: Int] = [0: 0]
    var newestState: UInt64 = 0
    /// The newest of our states the client acknowledged.
    var clientAcked: UInt64 = 0
    var size: (cols: Int, rows: Int) = (80, 24)
    var sizeAtState: [UInt64: (cols: Int, rows: Int)] = [0: (80, 24)]
    /// When set, the log is terminal output and every state is the screen it leaves; a
    /// frame then carries a screen diff from its base (`HostScreenDiff`), as stock
    /// mosh-server's do, instead of the bytes logged since. Such diffs do not extend each
    /// other byte for byte.
    var screens: [UInt64: HostScreen]?
    /// The echo acknowledgement frames carry. `nil`: the newest input state, at once. The
    /// stock server names a state only about 50 ms after it passed the keys on (rule S-12).
    var echoAcknowledged: UInt64?

    // User input states.
    var inputStates: [UInt64: [UserAction]] = [0: []]
    var newestInput: UInt64 = 0
    var throwaway: UInt64 = 0
    var receivedShutdown = false
    /// A state became the newest that does not begin with the newest so far. The stock
    /// server aborts on that (observed: `Assertion '*i == *my_it' failed`, rule P-6).
    var aborted = false
    var lastClientTimestamp: UInt16?
    var instructionsReceived: [TransportInstruction] = []
    var fragmentSize = 1200

    init(key: [UInt8] = ScriptedServer.key) {
        self.codec = try! DatagramCodec(key: key)
    }

    /// All user actions of the newest input state, with adjacent key actions joined.
    var typed: [UInt8] {
        var bytes = [UInt8]()
        for case .keys(let keys) in self.inputStates[self.newestInput] ?? [] { bytes.append(contentsOf: keys) }
        return bytes
    }

    var resizes: [(cols: Int, rows: Int)] {
        var result: [(cols: Int, rows: Int)] = []
        for case .resize(let cols, let rows) in self.inputStates[self.newestInput] ?? [] { result.append((cols, rows)) }
        return result
    }

    /// Feeds a client datagram. Returns the decoded instruction when one completed.
    @discardableResult
    mutating func receive(_ datagram: [UInt8]) -> TransportInstruction? {
        guard let packet = try? self.codec.open(datagram, from: .toServer),
            self.replay.accept(packet.sequence) != .rejected
        else { return nil }
        self.lastClientTimestamp = packet.timestamp
        guard let fragment = Fragment(decoding: packet.payload),
            let compressed = self.assembler.add(fragment),
            let raw = try? Zlib.decompress(compressed, maxOutput: 1 << 24),
            let instruction = try? TransportInstruction(decoding: raw)
        else { return nil }
        self.instructionsReceived.append(instruction)

        if instruction.ackNumber != TransportInstruction.shutdownNumber,
            self.states[instruction.ackNumber] != nil, instruction.ackNumber > self.clientAcked
        {
            self.clientAcked = instruction.ackNumber
        }
        if instruction.newNumber == TransportInstruction.shutdownNumber {
            self.receivedShutdown = true
            return instruction
        }
        // Like a real receiver: apply only on a base we hold, ignore states we already have.
        if self.inputStates[instruction.newNumber] == nil, let base = self.inputStates[instruction.oldNumber],
            let message = try? UserMessage(decoding: instruction.diff)
        {
            let actions = base + message.actions
            self.inputStates[instruction.newNumber] = actions
            if instruction.newNumber > self.newestInput {
                let newest = self.inputStates[self.newestInput] ?? []
                if !(actions.count >= newest.count && Array(actions.prefix(newest.count)) == newest) {
                    self.aborted = true
                }
                self.newestInput = instruction.newNumber
                for case .resize(let cols, let rows) in message.actions where (cols, rows) != self.size {
                    self.size = (cols, rows)
                    // A size change repaints: model it as fresh output.
                    self.produce(Array("<repaint \(cols)x\(rows)>".utf8))
                }
            }
        }
        self.throwaway = max(self.throwaway, instruction.throwawayNumber)
        self.inputStates = self.inputStates.filter { $0.key >= self.throwaway }
        return instruction
    }

    /// The remote program printed something: a new host state.
    mutating func produce(_ bytes: [UInt8]) {
        self.log.append(contentsOf: bytes)
        self.newestState += 1
        self.states[self.newestState] = self.log.count
        self.sizeAtState[self.newestState] = self.size
        if var screen = self.screens?[self.newestState - 1] {
            precondition(screen.apply(bytes), "the scripted output is outside the screen model")
            self.screens?[self.newestState] = screen
        }
    }

    /// One datagram set that brings a client holding `base` to the newest state.
    /// `base` defaults to the newest state the client acknowledged.
    mutating func frame(
        from base: UInt64? = nil,
        timestamp: UInt16 = 0,
        timestampReply: UInt16 = MoshPacket.noTimestampReply,
        shutdown: Bool = false,
        ackShutdown: Bool = false
    ) -> [[UInt8]] {
        let base = base ?? self.clientAcked
        var instruction = TransportInstruction()
        instruction.oldNumber = base
        instruction.newNumber = shutdown ? TransportInstruction.shutdownNumber : self.newestState
        instruction.ackNumber = ackShutdown ? TransportInstruction.shutdownNumber : self.newestInput
        instruction.throwawayNumber = self.clientAcked
        var operations: [HostOperation] = []
        if let baseSize = self.sizeAtState[base], baseSize != self.size {
            operations.append(.resize(cols: self.size.cols, rows: self.size.rows))
        }
        let start = self.states[base] ?? 0
        if let screens = self.screens, let old = screens[base], let new = screens[self.newestState] {
            let bytes = HostScreenDiff.bytes(from: old, to: new)
            if !bytes.isEmpty { operations.append(.hostBytes(bytes)) }
        } else if start < self.log.count {
            operations.append(.hostBytes(Array(self.log[start...])))
        }
        operations.append(.echoAck(self.echoAcknowledged ?? self.newestInput))
        instruction.diff = HostMessage(operations: operations).encoded()
        return self.datagrams(for: instruction, timestamp: timestamp, timestampReply: timestampReply)
    }

    mutating func datagrams(
        for instruction: TransportInstruction,
        timestamp: UInt16 = 0,
        timestampReply: UInt16 = MoshPacket.noTimestampReply
    ) -> [[UInt8]] {
        let compressed = Zlib.compress(instruction.encoded())
        let fragments = Fragment.split(compressed, id: self.fragmentID, maxContents: self.fragmentSize)!
        self.fragmentID += 1
        return fragments.map { fragment in
            let packet = MoshPacket(
                sequence: self.sequence, timestamp: timestamp, timestampReply: timestampReply, payload: fragment.encoded())
            self.sequence += 1
            return try! self.codec.seal(direction: .toClient, packet: packet)
        }
    }
}

extension MoshCore.Config {
    /// No random padding, so tests can reason about sizes.
    static var forTests: MoshCore.Config {
        var config = MoshCore.Config()
        config.chaffMax = 0
        return config
    }

    /// The receiver that holds one state only, as before ADR 0019.
    static var withoutScreenModel: MoshCore.Config {
        var config = MoshCore.Config.forTests
        config.screenModel = false
        return config
    }
}
