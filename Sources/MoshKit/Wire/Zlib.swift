import Foundation

/// A small zlib (RFC 1950) / DEFLATE (RFC 1951) codec in pure Swift, written from the RFCs.
///
/// Mosh compresses every transport instruction as one zlib stream. Decompression supports
/// everything DEFLATE allows (stored, fixed and dynamic Huffman blocks) with a hard output
/// limit. Compression only emits stored blocks: client instructions are keystrokes and resize
/// events, usually a few dozen bytes, and stock mosh-server 1.4.0 accepts stored blocks
/// (verified, see `docs/mosh-provenance.md`).
enum Zlib {
    enum Failure: Error, Equatable {
        case truncated
        case invalidHeader
        case invalidBlock
        case invalidCode
        case invalidDistance
        case checksumMismatch
        case outputTooLarge
    }

    // MARK: Compression (stored blocks)

    static func compress(_ input: [UInt8]) -> [UInt8] {
        var output: [UInt8] = [0x78, 0x01]  // CM=8, CINFO=7, no dictionary, FCHECK
        output.reserveCapacity(input.count + 16 + (input.count / 65535) * 5)
        var position = 0
        repeat {
            let count = min(65535, input.count - position)
            let final: UInt8 = position + count == input.count ? 1 : 0
            output.append(final)  // BFINAL, BTYPE=00, padding
            output.append(UInt8(count & 0xff))
            output.append(UInt8(count >> 8))
            output.append(UInt8(~count & 0xff))
            output.append(UInt8((~count >> 8) & 0xff))
            output.append(contentsOf: input[position..<position + count])
            position += count
        } while position < input.count
        let checksum = self.adler32(input)
        output.append(UInt8(checksum >> 24))
        output.append(UInt8((checksum >> 16) & 0xff))
        output.append(UInt8((checksum >> 8) & 0xff))
        output.append(UInt8(checksum & 0xff))
        return output
    }

    static func adler32(_ data: [UInt8]) -> UInt32 {
        var a: UInt32 = 1
        var b: UInt32 = 0
        var index = 0
        while index < data.count {
            // 5552 is the largest block for which the sums cannot overflow UInt32.
            let end = min(data.count, index + 5552)
            while index < end {
                a &+= UInt32(data[index])
                b &+= a
                index += 1
            }
            a %= 65521
            b %= 65521
        }
        return b << 16 | a
    }

    // MARK: Decompression

    /// Decompresses one zlib stream. Throws when the stream is malformed, truncated, has a
    /// wrong checksum, or would produce more than `maxOutput` bytes. Trailing bytes after the
    /// checksum are rejected.
    static func decompress(_ input: [UInt8], maxOutput: Int) throws -> [UInt8] {
        guard input.count >= 6 else { throw Failure.truncated }
        let cmf = input[0]
        let flg = input[1]
        guard cmf & 0x0f == 8, cmf >> 4 <= 7, (Int(cmf) << 8 | Int(flg)) % 31 == 0, flg & 0x20 == 0 else {
            throw Failure.invalidHeader
        }
        var reader = BitReader(bytes: input, position: 2)
        var output = [UInt8]()
        try self.inflate(&reader, into: &output, maxOutput: maxOutput)
        reader.alignToByte()
        guard reader.position + 4 <= input.count else { throw Failure.truncated }
        let expected =
            UInt32(input[reader.position]) << 24 | UInt32(input[reader.position + 1]) << 16
            | UInt32(input[reader.position + 2]) << 8 | UInt32(input[reader.position + 3])
        guard expected == self.adler32(output) else { throw Failure.checksumMismatch }
        guard reader.position + 4 == input.count else { throw Failure.invalidBlock }
        return output
    }

    private struct BitReader {
        let bytes: [UInt8]
        var position: Int
        var bitBuffer: UInt32 = 0
        var bitCount = 0

        init(bytes: [UInt8], position: Int) {
            self.bytes = bytes
            self.position = position
        }

        mutating func bits(_ count: Int) throws -> Int {
            while self.bitCount < count {
                guard self.position < self.bytes.count else { throw Failure.truncated }
                self.bitBuffer |= UInt32(self.bytes[self.position]) << UInt32(self.bitCount)
                self.position += 1
                self.bitCount += 8
            }
            let value = Int(self.bitBuffer & ((1 << UInt32(count)) - 1))
            self.bitBuffer >>= UInt32(count)
            self.bitCount -= count
            return value
        }

        /// Drops the bits left in the current byte.
        mutating func alignToByte() {
            self.bitBuffer = 0
            self.bitCount = 0
        }
    }

    /// A canonical Huffman code (RFC 1951 §3.2.2), decoded bit by bit.
    private struct Huffman {
        /// Number of codes of each length.
        var counts = [Int](repeating: 0, count: 16)
        /// Symbols ordered by code.
        var symbols: [Int]

        init(lengths: [Int]) throws {
            self.symbols = [Int](repeating: 0, count: lengths.count)
            for length in lengths { self.counts[length] += 1 }
            self.counts[0] = 0
            // Reject over-subscribed sets; incomplete sets are allowed (a single distance code).
            var left = 1
            for length in 1..<16 {
                left <<= 1
                left -= self.counts[length]
                if left < 0 { throw Failure.invalidCode }
            }
            var offsets = [Int](repeating: 0, count: 16)
            for length in 1..<15 { offsets[length + 1] = offsets[length] + self.counts[length] }
            for (symbol, length) in lengths.enumerated() where length != 0 {
                self.symbols[offsets[length]] = symbol
                offsets[length] += 1
            }
        }

        func decode(_ reader: inout BitReader) throws -> Int {
            var code = 0
            var first = 0
            var index = 0
            for length in 1..<16 {
                code |= try reader.bits(1)
                let count = self.counts[length]
                if code - count < first {
                    return self.symbols[index + (code - first)]
                }
                index += count
                first += count
                first <<= 1
                code <<= 1
            }
            throw Failure.invalidCode
        }
    }

    private static let lengthBase = [
        3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
    ]
    private static let lengthExtra = [
        0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
    ]
    private static let distanceBase = [
        1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097,
        6145, 8193, 12289, 16385, 24577,
    ]
    private static let distanceExtra = [
        0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
    ]
    private static let codeLengthOrder = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

    private static func inflate(_ reader: inout BitReader, into output: inout [UInt8], maxOutput: Int) throws {
        var final = false
        while !final {
            final = try reader.bits(1) == 1
            switch try reader.bits(2) {
            case 0:
                reader.alignToByte()
                guard reader.position + 4 <= reader.bytes.count else { throw Failure.truncated }
                let length = Int(reader.bytes[reader.position]) | Int(reader.bytes[reader.position + 1]) << 8
                let inverse = Int(reader.bytes[reader.position + 2]) | Int(reader.bytes[reader.position + 3]) << 8
                guard length == ~inverse & 0xffff else { throw Failure.invalidBlock }
                reader.position += 4
                guard reader.position + length <= reader.bytes.count else { throw Failure.truncated }
                guard output.count + length <= maxOutput else { throw Failure.outputTooLarge }
                output.append(contentsOf: reader.bytes[reader.position..<reader.position + length])
                reader.position += length
            case 1:
                var lengths = [Int](repeating: 8, count: 288)
                for symbol in 144..<256 { lengths[symbol] = 9 }
                for symbol in 256..<280 { lengths[symbol] = 7 }
                let literals = try Huffman(lengths: lengths)
                let distances = try Huffman(lengths: [Int](repeating: 5, count: 30))
                try self.inflateBlock(&reader, literals: literals, distances: distances, into: &output, maxOutput: maxOutput)
            case 2:
                let literalCount = try reader.bits(5) + 257
                let distanceCount = try reader.bits(5) + 1
                let codeLengthCount = try reader.bits(4) + 4
                guard literalCount <= 286, distanceCount <= 30 else { throw Failure.invalidBlock }
                var codeLengths = [Int](repeating: 0, count: 19)
                for index in 0..<codeLengthCount {
                    codeLengths[self.codeLengthOrder[index]] = try reader.bits(3)
                }
                let codeLengthCode = try Huffman(lengths: codeLengths)
                var lengths = [Int]()
                lengths.reserveCapacity(literalCount + distanceCount)
                while lengths.count < literalCount + distanceCount {
                    let symbol = try codeLengthCode.decode(&reader)
                    switch symbol {
                    case 0..<16:
                        lengths.append(symbol)
                    case 16:
                        guard let previous = lengths.last else { throw Failure.invalidBlock }
                        let repeatCount = 3 + (try reader.bits(2))
                        lengths.append(contentsOf: repeatElement(previous, count: repeatCount))
                    case 17:
                        lengths.append(contentsOf: repeatElement(0, count: 3 + (try reader.bits(3))))
                    default:
                        lengths.append(contentsOf: repeatElement(0, count: 11 + (try reader.bits(7))))
                    }
                }
                guard lengths.count == literalCount + distanceCount, lengths[256] != 0 else {
                    throw Failure.invalidBlock
                }
                let literals = try Huffman(lengths: Array(lengths[0..<literalCount]))
                let distances = try Huffman(lengths: Array(lengths[literalCount...]))
                try self.inflateBlock(&reader, literals: literals, distances: distances, into: &output, maxOutput: maxOutput)
            default:
                throw Failure.invalidBlock
            }
        }
    }

    private static func inflateBlock(
        _ reader: inout BitReader,
        literals: Huffman,
        distances: Huffman,
        into output: inout [UInt8],
        maxOutput: Int
    ) throws {
        while true {
            let symbol = try literals.decode(&reader)
            if symbol < 256 {
                guard output.count < maxOutput else { throw Failure.outputTooLarge }
                output.append(UInt8(symbol))
            } else if symbol == 256 {
                return
            } else {
                let lengthIndex = symbol - 257
                guard lengthIndex < self.lengthBase.count else { throw Failure.invalidCode }
                let length = self.lengthBase[lengthIndex] + (try reader.bits(self.lengthExtra[lengthIndex]))
                let distanceSymbol = try distances.decode(&reader)
                guard distanceSymbol < self.distanceBase.count else { throw Failure.invalidDistance }
                let distance = self.distanceBase[distanceSymbol] + (try reader.bits(self.distanceExtra[distanceSymbol]))
                guard distance <= output.count else { throw Failure.invalidDistance }
                guard output.count + length <= maxOutput else { throw Failure.outputTooLarge }
                var source = output.count - distance
                for _ in 0..<length {
                    output.append(output[source])
                    source += 1
                }
            }
        }
    }
}
