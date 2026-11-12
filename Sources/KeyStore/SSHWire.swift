import Foundation

/// Encoder for the SSH wire data types of RFC 4251 §5 (`uint32`, `string`, `mpint`).
struct SSHWriter {
    private(set) var bytes: [UInt8] = []

    mutating func writeUInt32(_ value: UInt32) {
        bytes.append(UInt8(truncatingIfNeeded: value >> 24))
        bytes.append(UInt8(truncatingIfNeeded: value >> 16))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        bytes.append(UInt8(truncatingIfNeeded: value))
    }

    mutating func writeString<C: Collection>(_ value: C) where C.Element == UInt8 {
        writeUInt32(UInt32(value.count))
        bytes.append(contentsOf: value)
    }

    mutating func writeString(_ value: String) {
        writeString(Array(value.utf8))
    }

    /// Writes an unsigned big-endian integer as an `mpint`: leading zero bytes stripped, one
    /// zero byte prepended when the high bit is set (so the value stays positive), zero as
    /// the empty string.
    mutating func writeMPInt<C: Collection>(unsigned magnitude: C) where C.Element == UInt8 {
        let trimmed = magnitude.drop(while: { $0 == 0 })
        if let first = trimmed.first, first & 0x80 != 0 {
            writeUInt32(UInt32(trimmed.count + 1))
            bytes.append(0)
        } else {
            writeUInt32(UInt32(trimmed.count))
        }
        bytes.append(contentsOf: trimmed)
    }

    mutating func writeRaw<C: Collection>(_ value: C) where C.Element == UInt8 {
        bytes.append(contentsOf: value)
    }

    /// Best-effort wipe of the buffer (used when it held private key material).
    mutating func wipe() {
        secureZero(&bytes)
        bytes.removeAll()
    }

    var data: Data { Data(bytes) }
}

/// Decoder for SSH wire data types. Every read is bounds-checked; failures throw
/// `OpenSSHKeyError.malformed` with a fixed reason that never contains input bytes.
struct SSHReader {
    private var bytes: [UInt8]
    private(set) var offset: Int = 0

    init<C: Collection>(_ bytes: C) where C.Element == UInt8 {
        self.bytes = Array(bytes)
    }

    var isAtEnd: Bool { offset == bytes.count }
    var remainingCount: Int { bytes.count - offset }

    mutating func readUInt32() throws -> UInt32 {
        guard remainingCount >= 4 else { throw OpenSSHKeyError.malformed("truncated uint32") }
        let value = UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
        offset += 4
        return value
    }

    mutating func readBytes(_ count: Int) throws -> [UInt8] {
        guard count >= 0, remainingCount >= count else {
            throw OpenSSHKeyError.malformed("truncated data")
        }
        let slice = Array(bytes[offset..<offset + count])
        offset += count
        return slice
    }

    mutating func readString() throws -> [UInt8] {
        let length = try readUInt32()
        guard Int(length) <= remainingCount else { throw OpenSSHKeyError.malformed("string length exceeds data") }
        return try readBytes(Int(length))
    }

    mutating func readUTF8String() throws -> String {
        let raw = try readString()
        guard let string = String(bytes: raw, encoding: .utf8) else {
            throw OpenSSHKeyError.malformed("invalid UTF-8 in string field")
        }
        return string
    }

    /// Reads a non-negative `mpint` and returns its magnitude left-padded to `width` bytes.
    mutating func readUnsignedMPInt(width: Int) throws -> [UInt8] {
        var raw = try readString()
        defer { secureZero(&raw) }
        if let first = raw.first, first & 0x80 != 0 {
            throw OpenSSHKeyError.malformed("negative mpint")
        }
        let trimmed = raw.drop(while: { $0 == 0 })
        guard trimmed.count <= width else { throw OpenSSHKeyError.malformed("mpint too large") }
        return [UInt8](repeating: 0, count: width - trimmed.count) + trimmed
    }

    /// Best-effort wipe of the reader's copy of the input (used for decrypted private sections).
    mutating func wipe() {
        secureZero(&bytes)
        bytes.removeAll()
        offset = 0
    }

    mutating func readRemaining() -> [UInt8] {
        let rest = Array(bytes[offset...])
        offset = bytes.count
        return rest
    }
}
