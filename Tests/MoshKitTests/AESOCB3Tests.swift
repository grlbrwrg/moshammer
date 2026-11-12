import Foundation
import Testing

@testable import MoshKit

/// RFC 7253 Appendix A.
@Suite struct AESOCB3Tests {
    static let rfcKey = hex("000102030405060708090A0B0C0D0E0F")

    /// (nonce, associated data, plaintext, ciphertext || tag): the 16 sample tuples.
    static let rfcVectors: [(String, String, String, String)] = [
        ("BBAA99887766554433221100", "", "", "785407BFFFC8AD9EDCC5520AC9111EE6"),
        (
            "BBAA99887766554433221101", "0001020304050607", "0001020304050607",
            "6820B3657B6F615A5725BDA0D3B4EB3A257C9AF1F8F03009"
        ),
        ("BBAA99887766554433221102", "0001020304050607", "", "81017F8203F081277152FADE694A0A00"),
        ("BBAA99887766554433221103", "", "0001020304050607", "45DD69F8F5AAE72414054CD1F35D82760B2CD00D2F99BFA9"),
        (
            "BBAA99887766554433221104", "000102030405060708090A0B0C0D0E0F", "000102030405060708090A0B0C0D0E0F",
            "571D535B60B277188BE5147170A9A22C3AD7A4FF3835B8C5701C1CCEC8FC3358"
        ),
        ("BBAA99887766554433221105", "000102030405060708090A0B0C0D0E0F", "", "8CF761B6902EF764462AD86498CA6B97"),
        (
            "BBAA99887766554433221106", "", "000102030405060708090A0B0C0D0E0F",
            "5CE88EC2E0692706A915C00AEB8B2396F40E1C743F52436BDF06D8FA1ECA343D"
        ),
        (
            "BBAA99887766554433221107", "000102030405060708090A0B0C0D0E0F1011121314151617",
            "000102030405060708090A0B0C0D0E0F1011121314151617",
            "1CA2207308C87C010756104D8840CE1952F09673A448A122C92C62241051F57356D7F3C90BB0E07F"
        ),
        (
            "BBAA99887766554433221108", "000102030405060708090A0B0C0D0E0F1011121314151617", "",
            "6DC225A071FC1B9F7C69F93B0F1E10DE"
        ),
        (
            "BBAA99887766554433221109", "", "000102030405060708090A0B0C0D0E0F1011121314151617",
            "221BD0DE7FA6FE993ECCD769460A0AF2D6CDED0C395B1C3CE725F32494B9F914D85C0B1EB38357FF"
        ),
        (
            "BBAA9988776655443322110A", "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F",
            "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F",
            "BD6F6C496201C69296C11EFD138A467ABD3C707924B964DEAFFC40319AF5A48540FBBA186C5553C68AD9F592A79A4240"
        ),
        (
            "BBAA9988776655443322110B", "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F", "",
            "FE80690BEE8A485D11F32965BC9D2A32"
        ),
        (
            "BBAA9988776655443322110C", "", "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F",
            "2942BFC773BDA23CABC6ACFD9BFD5835BD300F0973792EF46040C53F1432BCDFB5E1DDE3BC18A5F840B52E653444D5DF"
        ),
        (
            "BBAA9988776655443322110D",
            "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F2021222324252627",
            "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F2021222324252627",
            "D5CA91748410C1751FF8A2F618255B68A0A12E093FF454606E59F9C1D0DDC54B65E8628E568BAD7AED07BA06A4A69483A7035490C5769E60"
        ),
        (
            "BBAA9988776655443322110E",
            "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F2021222324252627", "",
            "C5CD9D1850C141E358649994EE701B68"
        ),
        (
            "BBAA9988776655443322110F", "",
            "000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F2021222324252627",
            "4412923493C57D5DE0D700F753CCE0D1D2D95060122E9F15A5DDBFC5787E50B5CC55EE507BCB084E479AD363AC366B95A98CA5F3000B1479"
        ),
    ]

    @Test func rfc7253SampleVectorsEncrypt() throws {
        let ocb = try AESOCB3(key: Self.rfcKey)
        for (nonce, ad, plaintext, expected) in Self.rfcVectors {
            let sealed = try ocb.seal(nonce: hex(nonce), plaintext: hex(plaintext), associatedData: hex(ad))
            #expect(hexString(sealed) == expected, "nonce \(nonce)")
        }
    }

    @Test func rfc7253SampleVectorsDecrypt() throws {
        let ocb = try AESOCB3(key: Self.rfcKey)
        for (nonce, ad, plaintext, sealed) in Self.rfcVectors {
            let opened = try ocb.open(nonce: hex(nonce), ciphertext: hex(sealed), associatedData: hex(ad))
            #expect(opened == hex(plaintext), "nonce \(nonce)")
        }
    }

    @Test func rfc7253NinetySixBitTagVector() throws {
        let ocb = try AESOCB3(key: hex("0F0E0D0C0B0A09080706050403020100"), tagLength: 12)
        let data = hex("000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F2021222324252627")
        let expected =
            "1792A4E31E0755FB03E31B22116E6C2DDF9EFD6E33D536F1A0124B0A55BAE884ED93481529C76B6AD0C515F4D1CDD4FDAC4F02AA"
        let sealed = try ocb.seal(nonce: hex("BBAA9988776655443322110D"), plaintext: data, associatedData: data)
        #expect(hexString(sealed) == expected)
        #expect(try ocb.open(nonce: hex("BBAA9988776655443322110D"), ciphertext: sealed, associatedData: data) == data)
    }

    /// The "wider variety of inputs" algorithm at the end of Appendix A, for AES-128.
    @Test(arguments: [
        (16, "67E944D23256C5E0B6C61FA22FDF1EA2"),
        (12, "77A3D8E73589158D25D01209"),
        (8, "192C9B7BD90BA06A"),
    ])
    func rfc7253IterativeTest(tagLength: Int, expected: String) throws {
        var key = [UInt8](repeating: 0, count: 16)
        key[15] = UInt8(tagLength * 8)
        let ocb = try AESOCB3(key: key, tagLength: tagLength)
        func nonce(_ value: Int) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 12)
            bytes[10] = UInt8(value >> 8)
            bytes[11] = UInt8(value & 0xff)
            return bytes
        }
        var collected = [UInt8]()
        for i in 0..<128 {
            let s = [UInt8](repeating: 0, count: i)
            collected += try ocb.seal(nonce: nonce(3 * i + 1), plaintext: s, associatedData: s)
            collected += try ocb.seal(nonce: nonce(3 * i + 2), plaintext: s)
            collected += try ocb.seal(nonce: nonce(3 * i + 3), plaintext: [], associatedData: s)
        }
        #expect(collected.count == 128 * 127 + 128 * 3 * tagLength)
        let output = try ocb.seal(nonce: nonce(385), plaintext: [], associatedData: collected)
        #expect(hexString(output) == expected)
    }

    /// Internal values the RFC lists for the last sample vector.
    @Test func rfc7253DoublingValues() throws {
        let lStar = hex("C6A13B37878F5B826F4F8162A1C8D879")
        let lDollar = AESOCB3.double(lStar)
        #expect(hexString(lDollar) == "8D42766F0F1EB704DE9F02C54391B075")
        let l0 = AESOCB3.double(lDollar)
        #expect(hexString(l0) == "1A84ECDE1E3D6E09BD3E058A8723606D")
        #expect(hexString(AESOCB3.double(l0)) == "3509D9BC3C7ADC137A7C0B150E46C0DA")
    }

    /// Mosh's parameters (12-byte nonce of four zero bytes and the 64-bit sequence, no
    /// associated data), checked against OpenSSL's OCB through Python `cryptography`:
    /// key 40…4F, plaintext byte i = (7i + 3) mod 256.
    @Test func crossImplementationVectorsForMoshParameters() throws {
        let vectors: [(String, Int, String)] = [
            ("000000000000000000000000", 0, "5fb88aaf567026e4e320ecf42965ec0c"),
            ("000000000000000000000001", 1, "2449c7eaf6ef2a5136687d14752be05834"),
            ("000000008000000000000005", 15, "6c70ff6a5d0d433d0ff6a94d1ca2ff07048dcd8dbd6e5dbba15d348f953fd6"),
            ("000000000000000000000002", 16, "da9606b17b096b4f3094f4ae04b9cfda6877af70ed70bb64632232cfa5bb4370"),
            ("000000000000000000000003", 17, "80a54a7ab79c0105e0174f1e56743e5fe869df9d0d866f81a703a00c4c7b3f068d"),
            (
                "000000007fffffffffffffff", 33,
                "cc08e6f643c275683b49e595f43f11f50f7ba8b0dfed56b731b5e49172ba1b2d046f8b4a0ca9bc88bedf4a2214be67e8cd"
            ),
            (
                "000000000123456789abcdef", 100,
                "48b0bbd17ab6b0631266d5e833e781dea70b0c6a269b13e93550bc90086d05387c8ae6465e81ee9688699caf5c2cd9ecc4f8606bf1b1a61a9c5a6ab0dc53c90b3659e48c6217817c48bd56f49b4322c1b29a3a75fd016882c7d0dd38d081621b0cda575f5a2b4cd55eaa2802070379678fcdcf44"
            ),
        ]
        let ocb = try AESOCB3(key: [UInt8](0x40...0x4f))
        for (nonce, length, expected) in vectors {
            let plaintext = (0..<length).map { UInt8(truncatingIfNeeded: $0 * 7 + 3) }
            let sealed = try ocb.seal(nonce: hex(nonce), plaintext: plaintext)
            #expect(sealed == hex(expected), "length \(length)")
            #expect(try ocb.open(nonce: hex(nonce), ciphertext: sealed) == plaintext)
        }
    }

    @Test func rejectsEveryTamperedBit() throws {
        let ocb = try AESOCB3(key: Self.rfcKey)
        let nonce = hex("BBAA99887766554433221104")
        let sealed = try ocb.seal(nonce: nonce, plaintext: Array("attack at dawn, or later".utf8))
        for index in sealed.indices {
            for bit in 0..<8 {
                var tampered = sealed
                tampered[index] ^= 1 << UInt8(bit)
                #expect(throws: AESOCB3.Failure.authenticationFailed) {
                    try ocb.open(nonce: nonce, ciphertext: tampered)
                }
            }
        }
        // Wrong nonce, wrong associated data, truncation.
        #expect(throws: AESOCB3.Failure.authenticationFailed) {
            try ocb.open(nonce: hex("BBAA99887766554433221105"), ciphertext: sealed)
        }
        #expect(throws: AESOCB3.Failure.authenticationFailed) {
            try ocb.open(nonce: nonce, ciphertext: sealed, associatedData: [1])
        }
        #expect(throws: AESOCB3.Failure.authenticationFailed) {
            try ocb.open(nonce: nonce, ciphertext: Array(sealed.dropLast()))
        }
        #expect(throws: AESOCB3.Failure.authenticationFailed) {
            try ocb.open(nonce: nonce, ciphertext: [1, 2, 3])
        }
    }

    @Test func rejectsInvalidParameters() throws {
        #expect(throws: AESOCB3.Failure.invalidParameter) { try AESOCB3(key: [1, 2, 3]) }
        #expect(throws: AESOCB3.Failure.invalidParameter) { try AESOCB3(key: Self.rfcKey, tagLength: 17) }
        let ocb = try AESOCB3(key: Self.rfcKey)
        #expect(throws: AESOCB3.Failure.invalidParameter) {
            try ocb.seal(nonce: [UInt8](repeating: 0, count: 16), plaintext: [])
        }
    }
}
