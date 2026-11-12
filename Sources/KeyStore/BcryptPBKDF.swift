import Crypto

// bcrypt_pbkdf as used by OpenSSH to derive the key and IV for encrypted
// `openssh-key-v1` private keys.
//
// Written for Moshammer from the algorithm description in OpenBSD's
// lib/libutil/bcrypt_pbkdf.c (Ted Unangst, 2013; ISC licence) and the Blowfish
// description in Schneier, "Description of a New Variable-Length Key, 64-Bit Block
// Cipher (Blowfish)", FSE 1993 (public domain), including the "expensive key
// schedule" (EksBlowfish) of Provos & Mazières, "A Future-Adaptable Password
// Scheme", USENIX 1999. No code was copied. The Blowfish initial state is computed
// from pi (BlowfishInitialState.swift).
//
// Summary of the construction:
//   sha2pass = SHA512(password)
//   for each 32-byte output block `count` (1-based):
//     sha2salt = SHA512(salt ‖ BE32(count))
//     tmp = out = bcrypt_hash(sha2pass, sha2salt)
//     repeat rounds-1 times: tmp = bcrypt_hash(sha2pass, SHA512(tmp)); out ^= tmp
//     scatter out[i] to key[i * stride + (count - 1)]   (non-linear output layout)
//   bcrypt_hash(pass, salt):
//     state = EksBlowfish setup: expandstate(salt, pass), then 64 × (expand0(salt), expand0(pass))
//     encrypt "OxychromaticBlowfishSwatDynamite" (8 big-endian words) 64 times in ECB
//     output each word little-endian.

enum BcryptPBKDF {
    static let hashSize = 32

    /// Derives `keyLength` bytes. Preconditions match OpenBSD: non-empty password and salt,
    /// rounds ≥ 1, 1 ≤ keyLength ≤ 1024.
    static func deriveKey(password: [UInt8], salt: [UInt8], rounds: Int, keyLength: Int) -> [UInt8]? {
        guard rounds >= 1, !password.isEmpty, !salt.isEmpty, keyLength >= 1,
              keyLength <= hashSize * hashSize, salt.count <= 1 << 20
        else { return nil }

        let stride = (keyLength + hashSize - 1) / hashSize
        let amount = (keyLength + stride - 1) / stride

        var sha2pass = Array(SHA512.hash(data: password))
        defer { secureZero(&sha2pass) }
        var key = [UInt8](repeating: 0, count: keyLength)
        var out = [UInt8](repeating: 0, count: hashSize)
        var tmp = [UInt8](repeating: 0, count: hashSize)
        defer {
            secureZero(&out)
            secureZero(&tmp)
        }

        var remaining = keyLength
        var count: UInt32 = 1
        while remaining > 0 {
            var countedSalt = salt
            countedSalt += [UInt8(count >> 24), UInt8(truncatingIfNeeded: count >> 16),
                            UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count)]
            var sha2salt = Array(SHA512.hash(data: countedSalt))
            tmp = bcryptHash(sha2pass: sha2pass, sha2salt: sha2salt)
            out = tmp
            for _ in 1..<rounds {
                sha2salt = Array(SHA512.hash(data: tmp))
                tmp = bcryptHash(sha2pass: sha2pass, sha2salt: sha2salt)
                for j in 0..<hashSize { out[j] ^= tmp[j] }
            }
            secureZero(&sha2salt)

            var written = 0
            for i in 0..<min(amount, remaining) {
                let destination = i * stride + Int(count - 1)
                if destination >= keyLength { break }
                key[destination] = out[i]
                written += 1
            }
            remaining -= written
            count += 1
        }
        return key
    }

    /// The bcrypt core with OpenSSH's parameters (64 setup rounds, 64 encryptions).
    static func bcryptHash(sha2pass: [UInt8], sha2salt: [UInt8]) -> [UInt8] {
        var state = Blowfish()
        state.expandState(data: sha2salt, key: sha2pass)
        for _ in 0..<64 {
            state.expandZeroState(key: sha2salt)
            state.expandZeroState(key: sha2pass)
        }

        let magic = Array("OxychromaticBlowfishSwatDynamite".utf8)
        var cdata = [UInt32](repeating: 0, count: 8)
        var position = 0
        for i in 0..<8 { cdata[i] = Blowfish.streamToWord(magic, &position) }
        for _ in 0..<64 {
            for block in 0..<4 {
                let (l, r) = state.encrypt(cdata[2 * block], cdata[2 * block + 1])
                cdata[2 * block] = l
                cdata[2 * block + 1] = r
            }
        }

        var output = [UInt8](repeating: 0, count: hashSize)
        for i in 0..<8 {
            // bcrypt_pbkdf emits each word little-endian.
            output[4 * i] = UInt8(truncatingIfNeeded: cdata[i])
            output[4 * i + 1] = UInt8(truncatingIfNeeded: cdata[i] >> 8)
            output[4 * i + 2] = UInt8(truncatingIfNeeded: cdata[i] >> 16)
            output[4 * i + 3] = UInt8(truncatingIfNeeded: cdata[i] >> 24)
        }
        state.wipe()
        return output
    }
}

/// Blowfish with the EksBlowfish key-schedule primitives needed by bcrypt.
struct Blowfish {
    /// P-array (18 words) followed by the four S-boxes (256 words each).
    private var state: [UInt32] = blowfishInitialState
    private static let sBase = 18

    /// Plain Blowfish with a standard key schedule (used for known-answer tests).
    init(key: [UInt8]) {
        expandZeroState(key: key)
    }

    /// The initial (pi) state, unkeyed.
    init() {}

    /// Reads four bytes cyclically from `data` as a big-endian word.
    static func streamToWord(_ data: [UInt8], _ position: inout Int) -> UInt32 {
        var word: UInt32 = 0
        for _ in 0..<4 {
            if position >= data.count { position = 0 }
            word = word << 8 | UInt32(data[position])
            position += 1
        }
        return word
    }

    func encrypt(_ left: UInt32, _ right: UInt32) -> (UInt32, UInt32) {
        state.withUnsafeBufferPointer { Self.encipher($0, left, right) }
    }

    @inline(__always)
    private static func encipher(_ s: UnsafeBufferPointer<UInt32>, _ left: UInt32, _ right: UInt32) -> (UInt32, UInt32) {
        var l = left ^ s[0]
        var r = right
        var round = 1
        while round <= 16 {
            r ^= f(s, l) ^ s[round]
            l ^= f(s, r) ^ s[round + 1]
            round += 2
        }
        return (r ^ s[17], l)
    }

    @inline(__always)
    private static func f(_ s: UnsafeBufferPointer<UInt32>, _ x: UInt32) -> UInt32 {
        let a = s[sBase + Int(x >> 24)]
        let b = s[sBase + 256 + Int((x >> 16) & 0xFF)]
        let c = s[sBase + 512 + Int((x >> 8) & 0xFF)]
        let d = s[sBase + 768 + Int(x & 0xFF)]
        return ((a &+ b) ^ c) &+ d
    }

    /// EksBlowfish `ExpandKey(state, salt, key)`: XOR the key into P, then re-encrypt the whole
    /// state, mixing in the salt (`data`) before each block.
    mutating func expandState(data: [UInt8], key: [UInt8]) {
        expand(key: key, data: data)
    }

    /// `ExpandKey(state, 0, key)` — the ordinary Blowfish key schedule.
    mutating func expandZeroState(key: [UInt8]) {
        expand(key: key, data: nil)
    }

    private mutating func expand(key: [UInt8], data: [UInt8]?) {
        state.withUnsafeMutableBufferPointer { s in
            var keyPosition = 0
            for i in 0..<18 { s[i] ^= Self.streamToWord(key, &keyPosition) }

            var dataPosition = 0
            var l: UInt32 = 0, r: UInt32 = 0
            var i = 0
            while i < 18 + 1024 {
                if let data {
                    l ^= Self.streamToWord(data, &dataPosition)
                    r ^= Self.streamToWord(data, &dataPosition)
                }
                (l, r) = Self.encipher(UnsafeBufferPointer(s), l, r)
                s[i] = l
                s[i + 1] = r
                i += 2
            }
        }
    }

    mutating func wipe() {
        state.withUnsafeMutableBytes { secureZero($0) }
    }
}
