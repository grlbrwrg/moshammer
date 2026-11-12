import Foundation
import Testing
@testable import KeyStore

@Suite struct BlowfishTests {
    // Eric Young's Blowfish ECB test vectors (key, plaintext, ciphertext), as published with
    // Schneier's reference material.
    @Test(arguments: [
        ("0000000000000000", "0000000000000000", "4EF997456198DD78"),
        ("FFFFFFFFFFFFFFFF", "FFFFFFFFFFFFFFFF", "51866FD5B85ECB8A"),
        ("3000000000000000", "1000000000000001", "7D856F9A613063F2"),
        ("0123456789ABCDEF", "1111111111111111", "61F9C3802281B096"),
        ("FEDCBA9876543210", "0123456789ABCDEF", "0ACEAB0FC6A0A28D"),
    ])
    func ecbKnownAnswers(key: String, plaintext: String, ciphertext: String) {
        let cipher = Blowfish(key: hex(key))
        let block = hex(plaintext)
        let (l, r) = cipher.encrypt(word(block, 0), word(block, 4))
        #expect(String(format: "%08X%08X", l, r) == ciphertext)
    }

    @Test func initialStateIsPi() {
        #expect(blowfishInitialState.count == 18 + 1024)
        #expect(blowfishInitialState.first == 0x243F_6A88)
        #expect(blowfishInitialState[18] == 0xD131_0BA6)
        #expect(blowfishInitialState.last == 0x3AC3_72E6)
    }

    private func word(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        bytes[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }
}

// Known answers from golang.org/x/crypto/ssh/internal/bcrypt_pbkdf/bcrypt_pbkdf_test.go
// (BSD-3-Clause, Copyright 2014 The Go Authors), themselves taken from OpenBSD's regress
// tests and the openbsd-bugs thread referenced there. Only the test data is used.
@Suite struct BcryptPBKDFTests {
    @Test func bcryptHashKnownAnswer() {
        let pass = (0..<64).map { UInt8($0) }
        let salt = (0..<64).map { UInt8($0 + 64) }
        let result = BcryptPBKDF.bcryptHash(sha2pass: pass, sha2salt: salt)
        #expect(result == hex("87904870eef9deddf8e7611a140106e6aaf1a363d9a2c504db356443721eb555"))
    }

    @Test(arguments: [
        (12, Array("password".utf8), Array("salt".utf8),
         "1ae42c05d487bc02f64921a4ebe4ea93bcacfe135fda99974c06b7b01fae149a"),
        (3, Array("passwordy\u{0}PASSWORD\u{0}".utf8), Array("salty\u{0}SALT\u{0}".utf8),
         "7f310bd3e78c3280c59ce4595211a2928e8d4ec744c1ed2efc9f764e3388e0ad"),
        (8, Array("секретное слово".utf8), Array("посолить немножко".utf8),
         "8df43fc6fe131fc47f0c9e39224bd94c70b6fcc8ee8135faddf61156e6cb2733"
             + "ea765f315a3e1e4afc35bf8687d189254c1e05a6fe80c0617f9183d67260d6"
             + "a115c6c94e3603e2303fbb43a76a64523ffda686b1d4518543"),
    ] as [(Int, [UInt8], [UInt8], String)])
    func pbkdfKnownAnswers(rounds: Int, password: [UInt8], salt: [UInt8], expected: String) {
        let expectedBytes = hex(expected)
        let key = BcryptPBKDF.deriveKey(password: password, salt: salt, rounds: rounds, keyLength: expectedBytes.count)
        #expect(key == expectedBytes)
    }

    @Test func rejectsDegenerateParameters() {
        #expect(BcryptPBKDF.deriveKey(password: [], salt: [1], rounds: 1, keyLength: 32) == nil)
        #expect(BcryptPBKDF.deriveKey(password: [1], salt: [], rounds: 1, keyLength: 32) == nil)
        #expect(BcryptPBKDF.deriveKey(password: [1], salt: [1], rounds: 0, keyLength: 32) == nil)
        #expect(BcryptPBKDF.deriveKey(password: [1], salt: [1], rounds: 1, keyLength: 0) == nil)
    }
}
