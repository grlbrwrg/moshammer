import Crypto
import Foundation
import _CryptoExtras

/// AES-OCB3 authenticated encryption (RFC 7253), written from the RFC over the raw AES block
/// function of swift-crypto (`AES.permute` / `AES.inversePermute`).
///
/// Mosh uses AES-128, a 12-byte nonce, a 16-byte tag and no associated data. Other tag lengths
/// and associated data exist here only so that all RFC 7253 Appendix A vectors can be checked.
///
/// Security: the caller must never use a (key, nonce) pair twice (see `docs/mosh.md`).
/// Nothing in this file logs.
struct AESOCB3 {
    enum Failure: Error, Equatable {
        /// Key is not 16, 24 or 32 bytes, nonce is longer than 15 bytes, or the tag length is unsupported.
        case invalidParameter
        /// The ciphertext is shorter than a tag, or the tag does not match.
        case authenticationFailed
    }

    typealias Block = [UInt8]
    static let blockSize = 16

    private let key: SymmetricKey
    let tagLength: Int
    /// `L_*`, `L_$` and `L_0…` of RFC 7253 §4.1. `lTable` grows on demand.
    private let lStar: Block
    private let lDollar: Block
    private let lTable: [Block]

    /// - Parameters:
    ///   - key: 16, 24 or 32 bytes.
    ///   - tagLength: tag bytes, 1…16 (Mosh: 16).
    init(key: [UInt8], tagLength: Int = 16) throws {
        guard [16, 24, 32].contains(key.count), (1...16).contains(tagLength) else {
            throw Failure.invalidParameter
        }
        self.key = SymmetricKey(data: key)
        self.tagLength = tagLength
        var block = Block(repeating: 0, count: Self.blockSize)
        try AES.permute(&block, key: self.key)
        self.lStar = block
        self.lDollar = Self.double(block)
        // 48 entries cover messages up to 2^48 blocks; Mosh datagrams need a handful.
        var table: [Block] = []
        var next = Self.double(self.lDollar)
        for _ in 0..<48 {
            table.append(next)
            next = Self.double(next)
        }
        self.lTable = table
    }

    // MARK: Public operations

    /// Returns ciphertext followed by the tag.
    func seal(nonce: [UInt8], plaintext: [UInt8], associatedData: [UInt8] = []) throws -> [UInt8] {
        var offset = try self.initialOffset(nonce: nonce)
        var checksum = Block(repeating: 0, count: Self.blockSize)
        var output = [UInt8]()
        output.reserveCapacity(plaintext.count + self.tagLength)

        let fullBlocks = plaintext.count / Self.blockSize
        var block = Block(repeating: 0, count: Self.blockSize)
        for index in 0..<fullBlocks {
            let start = index * Self.blockSize
            Self.xor(&offset, self.lTable[(index + 1).trailingZeroBitCount])
            for i in 0..<Self.blockSize {
                let p = plaintext[start + i]
                checksum[i] ^= p
                block[i] = p ^ offset[i]
            }
            try AES.permute(&block, key: self.key)
            for i in 0..<Self.blockSize { output.append(block[i] ^ offset[i]) }
        }

        let rest = plaintext.count - fullBlocks * Self.blockSize
        if rest > 0 {
            Self.xor(&offset, self.lStar)
            var pad = offset
            try AES.permute(&pad, key: self.key)
            let start = fullBlocks * Self.blockSize
            for i in 0..<rest {
                let p = plaintext[start + i]
                checksum[i] ^= p
                output.append(p ^ pad[i])
            }
            checksum[rest] ^= 0x80
        }

        let tag = try self.tag(checksum: checksum, offset: offset, associatedData: associatedData)
        output.append(contentsOf: tag.prefix(self.tagLength))
        return output
    }

    /// Verifies the tag (in constant time) and returns the plaintext.
    func open(nonce: [UInt8], ciphertext: [UInt8], associatedData: [UInt8] = []) throws -> [UInt8] {
        guard ciphertext.count >= self.tagLength else { throw Failure.authenticationFailed }
        let bodyCount = ciphertext.count - self.tagLength
        var offset = try self.initialOffset(nonce: nonce)
        var checksum = Block(repeating: 0, count: Self.blockSize)
        var output = [UInt8]()
        output.reserveCapacity(bodyCount)

        let fullBlocks = bodyCount / Self.blockSize
        var block = Block(repeating: 0, count: Self.blockSize)
        for index in 0..<fullBlocks {
            let start = index * Self.blockSize
            Self.xor(&offset, self.lTable[(index + 1).trailingZeroBitCount])
            for i in 0..<Self.blockSize { block[i] = ciphertext[start + i] ^ offset[i] }
            try AES.inversePermute(&block, key: self.key)
            for i in 0..<Self.blockSize {
                let p = block[i] ^ offset[i]
                checksum[i] ^= p
                output.append(p)
            }
        }

        let rest = bodyCount - fullBlocks * Self.blockSize
        if rest > 0 {
            Self.xor(&offset, self.lStar)
            var pad = offset
            try AES.permute(&pad, key: self.key)
            let start = fullBlocks * Self.blockSize
            for i in 0..<rest {
                let p = ciphertext[start + i] ^ pad[i]
                checksum[i] ^= p
                output.append(p)
            }
            checksum[rest] ^= 0x80
        }

        let expected = try self.tag(checksum: checksum, offset: offset, associatedData: associatedData)
        // Constant-time comparison: accumulate all differences, no early exit.
        var difference: UInt8 = 0
        for i in 0..<self.tagLength {
            difference |= expected[i] ^ ciphertext[bodyCount + i]
        }
        guard difference == 0 else {
            // Do not hand out unauthenticated plaintext.
            throw Failure.authenticationFailed
        }
        return output
    }

    // MARK: RFC 7253 building blocks

    /// `double(S)`: multiplication by x in GF(2^128) (§2).
    static func double(_ block: Block) -> Block {
        var result = Block(repeating: 0, count: blockSize)
        // Constant-time: the reduction constant is masked, not branched on.
        let carryMask = UInt8(0) &- (block[0] >> 7)
        for i in 0..<blockSize - 1 {
            result[i] = (block[i] << 1) | (block[i + 1] >> 7)
        }
        result[blockSize - 1] = (block[blockSize - 1] << 1) ^ (0x87 & carryMask)
        return result
    }

    private static func xor(_ target: inout Block, _ other: Block) {
        for i in 0..<blockSize { target[i] ^= other[i] }
    }

    /// `Offset_0` from the nonce (§4.2, "Nonce-dependent and per-encryption variables").
    private func initialOffset(nonce: [UInt8]) throws -> Block {
        guard nonce.count <= 15 else { throw Failure.invalidParameter }
        var formatted = Block(repeating: 0, count: Self.blockSize)
        // num2str(TAGLEN mod 128, 7) in the top seven bits.
        formatted[0] = UInt8(truncatingIfNeeded: ((self.tagLength * 8) % 128) << 1)
        formatted[Self.blockSize - 1 - nonce.count] |= 0x01
        for (i, byte) in nonce.enumerated() {
            formatted[Self.blockSize - nonce.count + i] = byte
        }
        let bottom = Int(formatted[Self.blockSize - 1] & 0x3f)
        formatted[Self.blockSize - 1] &= 0xc0
        var ktop = formatted
        try AES.permute(&ktop, key: self.key)
        // Stretch = Ktop || (Ktop[1..64] xor Ktop[9..72]), 192 bits.
        var stretch = ktop
        for i in 0..<8 { stretch.append(ktop[i] ^ ktop[i + 1]) }
        // Offset_0 = Stretch[1+bottom .. 128+bottom]
        let byteShift = bottom / 8
        let bitShift = bottom % 8
        var offset = Block(repeating: 0, count: Self.blockSize)
        for i in 0..<Self.blockSize {
            let high = stretch[i + byteShift] << bitShift
            let low = bitShift == 0 ? 0 : stretch[i + byteShift + 1] >> (8 - bitShift)
            offset[i] = high | low
        }
        return offset
    }

    /// `Tag = ENCIPHER(K, Checksum xor Offset xor L_$) xor HASH(K, A)`.
    private func tag(checksum: Block, offset: Block, associatedData: [UInt8]) throws -> Block {
        var tag = checksum
        Self.xor(&tag, offset)
        Self.xor(&tag, self.lDollar)
        try AES.permute(&tag, key: self.key)
        if !associatedData.isEmpty {
            Self.xor(&tag, try self.hash(associatedData))
        }
        return tag
    }

    /// `HASH(K, A)` (§4.1).
    private func hash(_ data: [UInt8]) throws -> Block {
        var sum = Block(repeating: 0, count: Self.blockSize)
        var offset = Block(repeating: 0, count: Self.blockSize)
        let fullBlocks = data.count / Self.blockSize
        var block = Block(repeating: 0, count: Self.blockSize)
        for index in 0..<fullBlocks {
            let start = index * Self.blockSize
            Self.xor(&offset, self.lTable[(index + 1).trailingZeroBitCount])
            for i in 0..<Self.blockSize { block[i] = data[start + i] ^ offset[i] }
            try AES.permute(&block, key: self.key)
            Self.xor(&sum, block)
        }
        let rest = data.count - fullBlocks * Self.blockSize
        if rest > 0 {
            Self.xor(&offset, self.lStar)
            block = offset
            let start = fullBlocks * Self.blockSize
            for i in 0..<rest { block[i] ^= data[start + i] }
            block[rest] ^= 0x80
            try AES.permute(&block, key: self.key)
            Self.xor(&sum, block)
        }
        return sum
    }
}
