import Foundation

/// Minimal hand-written Protocol Buffers wire coding (public encoding spec): varints and
/// length-delimited fields are all Mosh needs. Unknown fields of any standard wire type are
/// skipped; malformed input throws and never traps.
enum Protobuf {
    enum Failure: Error, Equatable {
        case truncated
        case malformedVarint
        case unsupportedWireType
        case invalidFieldNumber
        case unexpectedWireType
    }

    enum Value: Equatable {
        case varint(UInt64)
        case bytes(ArraySlice<UInt8>)
        case fixed64(UInt64)
        case fixed32(UInt32)
    }

    struct Reader {
        private let bytes: ArraySlice<UInt8>
        private var position: Int

        init(_ bytes: [UInt8]) {
            self.init(bytes[...])
        }

        init(_ bytes: ArraySlice<UInt8>) {
            self.bytes = bytes
            self.position = bytes.startIndex
        }

        var isAtEnd: Bool { self.position >= self.bytes.endIndex }

        /// The next field, or `nil` at the end of the message.
        mutating func next() throws -> (field: Int, value: Value)? {
            guard !self.isAtEnd else { return nil }
            let tag = try self.varint()
            let field = tag >> 3
            guard field >= 1, field <= 0x1fff_ffff else { throw Failure.invalidFieldNumber }
            switch tag & 7 {
            case 0:
                return (Int(field), .varint(try self.varint()))
            case 1:
                return (Int(field), .fixed64(try self.fixed(8)))
            case 2:
                let length = try self.varint()
                guard length <= UInt64(self.bytes.endIndex - self.position) else { throw Failure.truncated }
                let end = self.position + Int(length)
                defer { self.position = end }
                return (Int(field), .bytes(self.bytes[self.position..<end]))
            case 5:
                return (Int(field), .fixed32(UInt32(try self.fixed(4))))
            default:
                // Groups (3, 4) are deprecated and never used by Mosh; 6 and 7 do not exist.
                throw Failure.unsupportedWireType
            }
        }

        private mutating func varint() throws -> UInt64 {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while true {
                guard self.position < self.bytes.endIndex else { throw Failure.truncated }
                let byte = self.bytes[self.position]
                self.position += 1
                if shift == 63 {
                    // Tenth byte: only the lowest bit fits, and it must be the last byte.
                    guard byte <= 1 else { throw Failure.malformedVarint }
                }
                result |= UInt64(byte & 0x7f) << shift
                if byte & 0x80 == 0 { return result }
                shift += 7
                guard shift <= 63 else { throw Failure.malformedVarint }
            }
        }

        private mutating func fixed(_ count: Int) throws -> UInt64 {
            guard self.bytes.endIndex - self.position >= count else { throw Failure.truncated }
            var value: UInt64 = 0
            for i in 0..<count {
                value |= UInt64(self.bytes[self.position + i]) << UInt64(8 * i)
            }
            self.position += count
            return value
        }
    }

    struct Writer {
        private(set) var bytes: [UInt8] = []

        mutating func varint(field: Int, _ value: UInt64) {
            self.rawVarint(UInt64(field) << 3)
            self.rawVarint(value)
        }

        mutating func bytes(field: Int, _ value: [UInt8]) {
            self.rawVarint(UInt64(field) << 3 | 2)
            self.rawVarint(UInt64(value.count))
            self.bytes.append(contentsOf: value)
        }

        private mutating func rawVarint(_ value: UInt64) {
            var value = value
            while value >= 0x80 {
                self.bytes.append(UInt8(value & 0x7f) | 0x80)
                value >>= 7
            }
            self.bytes.append(UInt8(value))
        }
    }
}
