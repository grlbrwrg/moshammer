import Crypto
import Foundation
import Testing
@testable import KeyStore

@Suite struct PublicKeyFormatTests {
    @Test(arguments: [Fixtures.ed25519Plain, Fixtures.ed25519CTR, Fixtures.ed25519GCM, Fixtures.ecdsaPlain, Fixtures.ecdsaCTR])
    func pubFileRoundTripsAndFingerprintMatchesSSHKeygen(_ fixture: Fixture) throws {
        let key = try SSHPublicKey(authorizedKeysLine: fixture.publicKeyLine)
        let comment = fixture.publicKeyLine.split(separator: " ").last.map(String.init)
        #expect(key.authorizedKeysLine(comment: comment) == fixture.publicKeyLine)
        #expect(key.fingerprintSHA256 == fixture.fingerprint)
    }

    @Test func ed25519BlobLayout() throws {
        let key = Curve25519.Signing.PrivateKey().publicKey
        let ssh = SSHPublicKey(key)
        #expect(sshStrings(ssh.blob) == [Array("ssh-ed25519".utf8), Array(key.rawRepresentation)])
        #expect(ssh.blob.count == 4 + 11 + 4 + 32)
        #expect(ssh.authorizedKeysLine(comment: "me@phone").hasPrefix("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI"))
        #expect(ssh.authorizedKeysLine(comment: "a\nb") == "ssh-ed25519 \(ssh.blob.base64EncodedString()) a b")
    }

    @Test func p256BlobLayout() throws {
        let key = P256.Signing.PrivateKey().publicKey
        let ssh = SSHPublicKey(key)
        #expect(sshStrings(ssh.blob) == [
            Array("ecdsa-sha2-nistp256".utf8), Array("nistp256".utf8), Array(key.x963Representation),
        ])
        #expect(try SSHPublicKey(p256X963: key.x963Representation) == ssh)
        #expect(ssh.authorizedKeysLine().hasPrefix("ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABB"))
    }

    @Test func fingerprintHasNoPadding() {
        let fingerprint = SSHPublicKey(Curve25519.Signing.PrivateKey().publicKey).fingerprintSHA256
        #expect(fingerprint.hasPrefix("SHA256:"))
        #expect(fingerprint.count == 7 + 43)
        #expect(!fingerprint.contains("="))
    }

    @Test func rsaPublicKeyIsRejectedAsNonGoal() {
        #expect(throws: OpenSSHKeyError.rsaNotSupported) {
            try SSHPublicKey(authorizedKeysLine: Fixtures.rsaPlain.publicKeyLine)
        }
    }

    @Test func codableRoundTrip() throws {
        let key = SSHPublicKey(P256.Signing.PrivateKey().publicKey)
        let decoded = try JSONDecoder().decode(SSHPublicKey.self, from: JSONEncoder().encode(key))
        #expect(decoded == key)
    }
}

@Suite struct SignatureTests {
    @Test func ed25519SignatureBlobVerifiesWithSwiftCrypto() async throws {
        let key = SSHPrivateKey.generateEd25519(comment: "t")
        let message = Data("session-id-and-userauth-request".utf8)
        let blob = try await key.sign(message)
        let fields = sshStrings(blob)
        #expect(fields.count == 2)
        #expect(fields[0] == Array("ssh-ed25519".utf8))
        #expect(fields[1].count == 64)
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: sshStrings(key.publicKey.blob)[1])
        #expect(publicKey.isValidSignature(fields[1], for: message))
        #expect(key.publicKey.isValidSignature(blob, for: message))
        #expect(!key.publicKey.isValidSignature(blob, for: Data("other".utf8)))
    }

    @Test func p256SignatureBlobVerifiesWithSwiftCrypto() async throws {
        let key = SSHPrivateKey.generateP256()
        let message = Data("hello".utf8)
        for _ in 0..<20 {
            let blob = try await key.sign(message)
            let fields = sshStrings(blob)
            #expect(fields.count == 2)
            #expect(fields[0] == Array("ecdsa-sha2-nistp256".utf8))
            let mpints = sshStrings(Data(fields[1]))
            #expect(mpints.count == 2)
            let raw = mpints.flatMap { mpint -> [UInt8] in
                let trimmed = Array(mpint.drop(while: { $0 == 0 }))
                return [UInt8](repeating: 0, count: 32 - trimmed.count) + trimmed
            }
            for mpint in mpints {
                // Canonical mpint: positive, no superfluous leading zero.
                #expect(mpint.first.map { $0 & 0x80 == 0 } ?? true)
                if mpint.count > 1 && mpint[0] == 0 { #expect(mpint[1] & 0x80 != 0) }
            }
            let signature = try P256.Signing.ECDSASignature(rawRepresentation: raw)
            let publicKey = try P256.Signing.PublicKey(x963Representation: sshStrings(key.publicKey.blob)[2])
            #expect(publicKey.isValidSignature(signature, for: message))
            #expect(key.publicKey.isValidSignature(blob, for: message))
        }
    }

    @Test func ecdsaMPIntLeadingZeroHandling() throws {
        // r has the high bit set → 0x00 prepended (33 bytes); s has two leading zero bytes
        // and then a high-bit byte → stripped to 30 bytes, then 0x00 prepended (31 bytes).
        let r = [UInt8](repeating: 0x80, count: 32)
        let s: [UInt8] = [0x00, 0x00, 0xFF] + [UInt8](repeating: 0x11, count: 29)
        let blob = try SSHSignature.ecdsaP256Blob(.raw(Data(r + s)))
        let fields = sshStrings(blob)
        var expectedInner: [UInt8] = [0, 0, 0, 33, 0] + r
        expectedInner += [0, 0, 0, 31, 0] + s.dropFirst(2)
        #expect(fields[1] == expectedInner)

        // Small value without high bit: leading zeros stripped, nothing prepended.
        let small = [UInt8](repeating: 0, count: 31) + [0x7F]
        let blob2 = try SSHSignature.ecdsaP256Blob(.raw(Data(small + small)))
        #expect(sshStrings(blob2)[1] == [0, 0, 0, 1, 0x7F, 0, 0, 0, 1, 0x7F])
    }

    @Test func derAndRawProduceTheSameBlob() throws {
        let signature = try P256.Signing.PrivateKey().signature(for: Data("x".utf8))
        #expect(try SSHSignature.ecdsaP256Blob(.der(signature.derRepresentation))
            == SSHSignature.ecdsaP256Blob(.raw(signature.rawRepresentation)))
        #expect(throws: KeyStoreError.invalidSignature) { try SSHSignature.ecdsaP256Blob(.raw(Data(count: 63))) }
        #expect(throws: KeyStoreError.invalidSignature) { try SSHSignature.ecdsaP256Blob(.der(Data([0x30, 0x00]))) }
    }
}

@Suite struct OpenSSHImportTests {
    @Test(arguments: [
        (Fixtures.ed25519Plain, nil as String?),
        (Fixtures.ed25519CTR, Fixtures.passphrase),
        (Fixtures.ed25519GCM, Fixtures.passphrase),
        (Fixtures.ecdsaPlain, nil),
        (Fixtures.ecdsaCTR, Fixtures.passphrase),
    ])
    func importsFixtureMatchingPubFile(_ fixture: Fixture, passphrase: String?) async throws {
        #expect(try OpenSSHPrivateKey.isEncrypted(fixture.privateKey) == (passphrase != nil))
        let key = try OpenSSHPrivateKey.parse(fixture.privateKey, passphrase: passphrase)
        #expect(key.publicKey.authorizedKeysLine(comment: key.comment) == fixture.publicKeyLine)
        #expect(key.publicKey.fingerprintSHA256 == fixture.fingerprint)
        let message = Data("sign me".utf8)
        #expect(key.publicKey.isValidSignature(try await key.sign(message), for: message))
    }

    @Test(arguments: [Fixtures.ed25519CTR, Fixtures.ed25519GCM, Fixtures.ecdsaCTR])
    func wrongPassphrase(_ fixture: Fixture) {
        #expect(throws: OpenSSHKeyError.wrongPassphrase) {
            try OpenSSHPrivateKey.parse(fixture.privateKey, passphrase: "not-the-passphrase")
        }
    }

    @Test func passphraseRequired() {
        #expect(throws: OpenSSHKeyError.passphraseRequired) {
            try OpenSSHPrivateKey.parse(Fixtures.ed25519CTR.privateKey)
        }
    }

    @Test func rsaPrivateKeyIsRejectedAsNonGoal() {
        #expect(throws: OpenSSHKeyError.rsaNotSupported) {
            try OpenSSHPrivateKey.parse(Fixtures.rsaPlain.privateKey)
        }
        #expect(OpenSSHKeyError.rsaNotSupported.description.contains("non-goal"))
    }

    @Test func notAnOpenSSHKey() {
        #expect(throws: OpenSSHKeyError.notOpenSSHPrivateKey) {
            try OpenSSHPrivateKey.parse("-----BEGIN RSA PRIVATE KEY-----\nAAAA\n-----END RSA PRIVATE KEY-----\n")
        }
        #expect(throws: OpenSSHKeyError.notOpenSSHPrivateKey) {
            try OpenSSHPrivateKey.parse(fileText(Data("not-openssh-key\0".utf8)))
        }
    }

    @Test func malformedInputs() {
        #expect(throws: OpenSSHKeyError.malformed("invalid base64")) {
            try OpenSSHPrivateKey.parse(fileText(body: "!!!!"))
        }
        // Truncate the decoded body of a valid file.
        let full = decodedBody(Fixtures.ed25519Plain.privateKey)
        #expect(throws: OpenSSHKeyError.self) {
            try OpenSSHPrivateKey.parse(fileText(full.prefix(full.count - 40)))
        }
        // Flip a byte inside the (unencrypted) Ed25519 private key → mismatch with the public key.
        var tampered = full
        tampered[tampered.count - 60] ^= 0x01
        #expect(throws: OpenSSHKeyError.self) {
            try OpenSSHPrivateKey.parse(fileText(tampered))
        }
    }

    @Test func unsupportedCipherAndKDF() {
        #expect(throws: OpenSSHKeyError.unsupportedCipher("chacha20-poly1305@openssh.com")) {
            try OpenSSHPrivateKey.parse(fileText(header(cipher: "chacha20-poly1305@openssh.com", kdf: "bcrypt")), passphrase: "x")
        }
        #expect(throws: OpenSSHKeyError.unsupportedKDF("scrypt")) {
            try OpenSSHPrivateKey.parse(fileText(header(cipher: "aes256-ctr", kdf: "scrypt")), passphrase: "x")
        }
    }

    @Test func excessiveBcryptRoundsAreRefused() {
        var options = SSHWriter()
        options.writeString([UInt8](repeating: 1, count: 16))
        options.writeUInt32(OpenSSHPrivateKey.maximumBcryptRounds + 1)
        #expect(throws: OpenSSHKeyError.kdfRoundsTooHigh(OpenSSHPrivateKey.maximumBcryptRounds + 1)) {
            try OpenSSHPrivateKey.parse(fileText(header(cipher: "aes256-ctr", kdf: "bcrypt", options: options.bytes)), passphrase: "x")
        }
    }

    @Test func errorDescriptionsDoNotLeakPassphrase() {
        do {
            _ = try OpenSSHPrivateKey.parse(Fixtures.ed25519CTR.privateKey, passphrase: "hunter2-secret")
            Issue.record("expected failure")
        } catch {
            #expect(!"\(error)".contains("hunter2"))
            #expect(!String(reflecting: error).contains("hunter2"))
        }
    }

    // MARK: Helpers

    /// A minimal key file with a valid Ed25519 public key and the given header.
    private func header(cipher: String, kdf: String, options: [UInt8] = []) -> Data {
        var writer = SSHWriter()
        writer.writeRaw(Array("openssh-key-v1".utf8) + [0])
        writer.writeString(cipher)
        writer.writeString(kdf)
        writer.writeString(options)
        writer.writeUInt32(1)
        writer.writeString(SSHPublicKey(Curve25519.Signing.PrivateKey().publicKey).blob)
        writer.writeString([UInt8](repeating: 0, count: 64))
        return writer.data
    }
}

func fileText(_ data: Data) -> String {
    fileText(body: data.base64EncodedString())
}

func fileText(body: String) -> String {
    "-----BEGIN OPENSSH PRIVATE KEY-----\n\(body)\n-----END OPENSSH PRIVATE KEY-----\n"
}

func decodedBody(_ text: String) -> Data {
    let lines = text.split(separator: "\n").filter { !$0.hasPrefix("-----") }
    return Data(base64Encoded: lines.joined())!
}

@Suite struct OpenSSHExportTests {
    @Test(arguments: [SSHPrivateKey.generateEd25519(comment: "exported@moshammer"), SSHPrivateKey.generateP256(comment: "p256")])
    func exportReimports(_ key: SSHPrivateKey) throws {
        let text = OpenSSHPrivateKey.serializedString(key)
        #expect(text.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----\n"))
        #expect(text.hasSuffix("-----END OPENSSH PRIVATE KEY-----\n"))
        #expect(text.split(separator: "\n").allSatisfy { $0.count <= 70 || $0.hasPrefix("-----") })
        #expect(try !OpenSSHPrivateKey.isEncrypted(text))
        let reimported = try OpenSSHPrivateKey.parse(text)
        #expect(reimported.publicKey == key.publicKey)
        #expect(reimported.comment == key.comment)
        #expect(reimported.rawPrivateKey.constantTimeEquals(key.rawPrivateKey))
    }

    @Test func fixtureReexportsByteIdenticalApartFromCheckInts() throws {
        let original = decodedBody(Fixtures.ed25519Plain.privateKey)
        let key = try OpenSSHPrivateKey.parse(Fixtures.ed25519Plain.privateKey)
        let exported = decodedBody(OpenSSHPrivateKey.serializedString(key))
        #expect(exported.count == original.count)
        // Everything except the 8 random check-int bytes must match what ssh-keygen wrote.
        let checkOffset = firstPrivateSectionOffset(original)
        var a = Array(original), b = Array(exported)
        a.replaceSubrange(checkOffset..<checkOffset + 8, with: [UInt8](repeating: 0, count: 8))
        b.replaceSubrange(checkOffset..<checkOffset + 8, with: [UInt8](repeating: 0, count: 8))
        #expect(a == b)
    }

    @Test(.enabled(if: sshKeygenAvailable, "needs /usr/bin/ssh-keygen"),
          arguments: [SSHPrivateKey.generateEd25519(comment: "export-test"), SSHPrivateKey.generateP256(comment: "export-test")])
    func exportIsAcceptedBySSHKeygen(_ key: SSHPrivateKey) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("keystore-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("id")
        try OpenSSHPrivateKey.serialize(key).copyData().write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: sshKeygenPath)
        process.arguments = ["-y", "-f", file.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(process.terminationStatus == 0)
        #expect(printed == key.publicKey.authorizedKeysLine(comment: "export-test"))
    }

    /// Offset of the private section's first byte (after its length prefix).
    private func firstPrivateSectionOffset(_ data: Data) -> Int {
        var reader = SSHReader(data)
        _ = try! reader.readBytes(15)
        _ = try! reader.readString()
        _ = try! reader.readString()
        _ = try! reader.readString()
        _ = try! reader.readUInt32()
        _ = try! reader.readString()
        _ = try! reader.readUInt32()
        return reader.offset
    }
}
