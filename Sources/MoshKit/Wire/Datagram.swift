import Foundation

/// Who sent a datagram. The direction is the top bit of the 64-bit nonce (rule W-2).
enum MoshDirection: Sendable, Equatable {
    case toServer
    case toClient

    var bit: UInt64 {
        switch self {
        case .toServer: return 0
        case .toClient: return 1 << 63
        }
    }
}

/// A decrypted, authenticated datagram.
struct MoshPacket: Equatable, Sendable {
    /// 63-bit sequence number.
    var sequence: UInt64
    /// The sender's clock, low 16 bits of milliseconds.
    var timestamp: UInt16
    /// The sender's echo of our timestamp plus its hold time; ``noTimestampReply`` when absent.
    var timestampReply: UInt16
    var payload: [UInt8]

    static let noTimestampReply: UInt16 = 0xffff
}

/// Seals and opens Mosh datagrams (rules W-1 … W-4):
///
///     8 bytes   direction bit | 63-bit sequence, big endian (also the nonce's last 8 bytes)
///     N bytes   AES-128-OCB3 ciphertext of: timestamp (2) | timestamp reply (2) | payload
///     16 bytes  tag
struct DatagramCodec {
    enum Failure: Error, Equatable {
        case invalidKey
        case tooShort
        case wrongDirection
        case authenticationFailed
        case sequenceOutOfRange
    }

    static let maxSequence: UInt64 = (1 << 63) - 1
    /// Header, timestamps and tag.
    static let overhead = 8 + 4 + 16

    private let cipher: AESOCB3

    init(key: [UInt8]) throws {
        guard key.count == 16, let cipher = try? AESOCB3(key: key) else { throw Failure.invalidKey }
        self.cipher = cipher
    }

    static func nonce(direction: MoshDirection, sequence: UInt64) -> [UInt8] {
        let value = direction.bit | sequence
        var nonce = [UInt8](repeating: 0, count: 12)
        for i in 0..<8 {
            nonce[4 + i] = UInt8(truncatingIfNeeded: value >> UInt64(56 - 8 * i))
        }
        return nonce
    }

    /// The caller guarantees that `sequence` is used only once per key and direction.
    func seal(direction: MoshDirection, packet: MoshPacket) throws -> [UInt8] {
        guard packet.sequence <= Self.maxSequence else { throw Failure.sequenceOutOfRange }
        let nonce = Self.nonce(direction: direction, sequence: packet.sequence)
        var plaintext = [UInt8]()
        plaintext.reserveCapacity(4 + packet.payload.count)
        plaintext.append(UInt8(packet.timestamp >> 8))
        plaintext.append(UInt8(packet.timestamp & 0xff))
        plaintext.append(UInt8(packet.timestampReply >> 8))
        plaintext.append(UInt8(packet.timestampReply & 0xff))
        plaintext.append(contentsOf: packet.payload)
        guard let sealed = try? self.cipher.seal(nonce: nonce, plaintext: plaintext) else {
            throw Failure.invalidKey
        }
        return Array(nonce[4...]) + sealed
    }

    /// Authenticates and decrypts a datagram that must come from `direction`.
    func open(_ datagram: [UInt8], from direction: MoshDirection) throws -> MoshPacket {
        guard datagram.count >= Self.overhead else { throw Failure.tooShort }
        var header: UInt64 = 0
        for i in 0..<8 { header = header << 8 | UInt64(datagram[i]) }
        // A reflected copy of our own datagram authenticates under the shared key; the
        // direction bit tells it apart.
        guard header & (1 << 63) == direction.bit else { throw Failure.wrongDirection }
        let nonce = [0, 0, 0, 0] + datagram[0..<8]
        guard let plaintext = try? self.cipher.open(nonce: Array(nonce), ciphertext: Array(datagram[8...])) else {
            throw Failure.authenticationFailed
        }
        guard plaintext.count >= 4 else { throw Failure.tooShort }
        return MoshPacket(
            sequence: header & Self.maxSequence,
            timestamp: UInt16(plaintext[0]) << 8 | UInt16(plaintext[1]),
            timestampReply: UInt16(plaintext[2]) << 8 | UInt16(plaintext[3]),
            payload: Array(plaintext[4...])
        )
    }
}

/// Remembers which sequence numbers of the peer were already accepted: the newest one and a
/// 64-entry window below it (our own policy, rule P-1). Call it only with authenticated packets.
struct ReplayWindow: Sendable, Equatable {
    enum Verdict: Equatable {
        /// Newer than everything seen so far.
        case newest
        /// Older than the newest, but inside the window and not seen before.
        case outOfOrder
        /// Seen before, or older than the window.
        case rejected
    }

    private(set) var highest: UInt64?
    private var mask: UInt64 = 0

    mutating func accept(_ sequence: UInt64) -> Verdict {
        guard let highest = self.highest else {
            self.highest = sequence
            self.mask = 1
            return .newest
        }
        if sequence > highest {
            let shift = sequence - highest
            self.mask = shift >= 64 ? 1 : (self.mask << shift) | 1
            self.highest = sequence
            return .newest
        }
        let age = highest - sequence
        guard age < 64, self.mask & (1 << age) == 0 else { return .rejected }
        self.mask |= 1 << age
        return .outOfOrder
    }
}

/// One fragment of a compressed transport instruction (rule W-5):
/// `id (8) | final bit + fragment number (2) | bytes`.
struct Fragment: Equatable, Sendable {
    static let headerSize = 10
    static let maxFragmentNumber = 0x7fff

    var id: UInt64
    var number: Int
    var isFinal: Bool
    var contents: [UInt8]

    init(id: UInt64, number: Int, isFinal: Bool, contents: [UInt8]) {
        self.id = id
        self.number = number
        self.isFinal = isFinal
        self.contents = contents
    }

    init?(decoding payload: [UInt8]) {
        guard payload.count >= Self.headerSize else { return nil }
        var id: UInt64 = 0
        for i in 0..<8 { id = id << 8 | UInt64(payload[i]) }
        let word = Int(payload[8]) << 8 | Int(payload[9])
        self.id = id
        self.number = word & Self.maxFragmentNumber
        self.isFinal = word & 0x8000 != 0
        self.contents = Array(payload[Self.headerSize...])
    }

    func encoded() -> [UInt8] {
        var bytes = [UInt8]()
        bytes.reserveCapacity(Self.headerSize + self.contents.count)
        for i in 0..<8 { bytes.append(UInt8(truncatingIfNeeded: self.id >> UInt64(56 - 8 * i))) }
        let word = (self.isFinal ? 0x8000 : 0) | (self.number & Self.maxFragmentNumber)
        bytes.append(UInt8(word >> 8))
        bytes.append(UInt8(word & 0xff))
        bytes.append(contentsOf: self.contents)
        return bytes
    }

    /// Splits `data` into fragments of at most `maxContents` bytes. `nil` when that would need
    /// more than 32768 fragments.
    static func split(_ data: [UInt8], id: UInt64, maxContents: Int) -> [Fragment]? {
        precondition(maxContents > 0)
        let count = max(1, (data.count + maxContents - 1) / maxContents)
        guard count <= Self.maxFragmentNumber + 1 else { return nil }
        return (0..<count).map { index in
            let start = index * maxContents
            let end = min(data.count, start + maxContents)
            return Fragment(id: id, number: index, isFinal: index == count - 1, contents: Array(data[start..<end]))
        }
    }
}

/// Reassembles fragments, whatever their arrival order (our own policy, rule P-2):
///
/// - An instruction that fits one fragment is passed through at once, in whatever order it
///   arrives. This matters: the diff that applies to the state we hold may be an older
///   instruction than one we already saw. (Replays are stopped earlier, by ``ReplayWindow``.)
/// - Of the instructions that need several fragments, only one is collected at a time. The
///   peer's ids only grow, so a fragment with a higher id replaces the collection in progress
///   and fragments with lower ids are dropped.
struct FragmentAssembler: Sendable {
    /// Upper bound for one reassembled (still compressed) instruction.
    var maxTotalBytes: Int

    private var currentID: UInt64?
    private var pieces: [Int: [UInt8]] = [:]
    private var finalNumber: Int?
    private var totalBytes = 0
    /// The highest id of a multi-fragment instruction that was completed or given up.
    private var newestFinishedID: UInt64?

    init(maxTotalBytes: Int = 4 * 1024 * 1024) {
        self.maxTotalBytes = maxTotalBytes
    }

    /// Returns the complete compressed instruction once all its fragments arrived.
    mutating func add(_ fragment: Fragment) -> [UInt8]? {
        if fragment.isFinal, fragment.number == 0 {
            return fragment.contents.count <= self.maxTotalBytes ? fragment.contents : nil
        }
        if let finished = self.newestFinishedID, fragment.id <= finished { return nil }
        if let current = self.currentID, current != fragment.id {
            guard fragment.id > current else { return nil }
            self.finish()
        }
        self.currentID = fragment.id

        if fragment.isFinal {
            if let final = self.finalNumber, final != fragment.number {
                self.finish()
                return nil
            }
            self.finalNumber = fragment.number
        }
        if let final = self.finalNumber, fragment.number > final {
            self.finish()
            return nil
        }
        if let existing = self.pieces[fragment.number] {
            if existing != fragment.contents { self.finish() }
            return nil
        }
        guard self.totalBytes + fragment.contents.count <= self.maxTotalBytes else {
            self.finish()
            return nil
        }
        self.pieces[fragment.number] = fragment.contents
        self.totalBytes += fragment.contents.count

        guard let final = self.finalNumber, self.pieces.count == final + 1 else { return nil }
        var assembled = [UInt8]()
        assembled.reserveCapacity(self.totalBytes)
        for number in 0...final {
            guard let piece = self.pieces[number] else { return nil }
            assembled.append(contentsOf: piece)
        }
        self.finish()
        return assembled
    }

    /// Ends the collection in progress; its id is not accepted again.
    private mutating func finish() {
        if let current = self.currentID {
            self.newestFinishedID = max(self.newestFinishedID ?? 0, current)
        }
        self.currentID = nil
        self.pieces.removeAll(keepingCapacity: true)
        self.finalNumber = nil
        self.totalBytes = 0
    }
}
