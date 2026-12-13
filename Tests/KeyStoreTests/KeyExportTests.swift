import Foundation
import Testing
@testable import KeyStore

/// Exporting a private key as a passphrase-protected OpenSSH file (ADR 0030).
@Suite struct KeyExportTests {
    static let keys = [SSHPrivateKey.generateEd25519(comment: "exported@moshammer"), SSHPrivateKey.generateP256(comment: "p256")]

    // MARK: The file

    @Test(arguments: keys)
    func anEncryptedExportRoundTrips(_ key: SSHPrivateKey) throws {
        let text = string(try OpenSSHPrivateKey.serialize(key, passphrase: "correct horse battery", rounds: 2))
        #expect(text.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----\n"))
        #expect(text.hasSuffix("-----END OPENSSH PRIVATE KEY-----\n"))
        #expect(try OpenSSHPrivateKey.isEncrypted(text))

        let back = try OpenSSHPrivateKey.parse(text, passphrase: "correct horse battery")
        #expect(back.publicKey == key.publicKey)
        #expect(back.comment == key.comment)
        #expect(back.rawPrivateKey.constantTimeEquals(key.rawPrivateKey))

        #expect(throws: OpenSSHKeyError.wrongPassphrase) {
            try OpenSSHPrivateKey.parse(text, passphrase: "correct horse batter")
        }
        #expect(throws: OpenSSHKeyError.passphraseRequired) {
            try OpenSSHPrivateKey.parse(text)
        }
    }

    @Test func theHeaderIsWhatSSHKeygenWrites() throws {
        let key = SSHPrivateKey.generateEd25519(comment: "k")
        let text = string(try OpenSSHPrivateKey.serialize(key, passphrase: "a passphrase"))
        var reader = try SSHReader(OpenSSHPrivateKey.decodeArmor(text))
        let header = try OpenSSHPrivateKey.readHeader(&reader)
        #expect(header.cipher == "aes256-ctr")
        #expect(header.kdf == "bcrypt")
        var options = SSHReader(header.kdfOptions)
        #expect(try options.readString().count == 16)
        #expect(try options.readUInt32() == OpenSSHPrivateKey.exportBcryptRounds)
        #expect(options.isAtEnd)
        _ = try reader.readString()
        // The private section is padded to AES's block size.
        #expect(try reader.readString().count % 16 == 0)
        #expect(reader.isAtEnd)
    }

    @Test func eachExportHasItsOwnSalt() throws {
        let key = SSHPrivateKey.generateEd25519(comment: "k")
        let a = string(try OpenSSHPrivateKey.serialize(key, passphrase: "same", rounds: 1))
        let b = string(try OpenSSHPrivateKey.serialize(key, passphrase: "same", rounds: 1))
        #expect(a != b)
    }

    /// With ssh-keygen's salt, rounds and check integer, the export is byte for byte the
    /// file ssh-keygen wrote.
    @Test(arguments: [Fixtures.ed25519CTR, Fixtures.ecdsaCTR])
    func aFixtureReexportsByteIdentical(_ fixture: Fixture) throws {
        let original = try OpenSSHPrivateKey.decodeArmor(fixture.privateKey)
        var reader = SSHReader(original)
        let header = try OpenSSHPrivateKey.readHeader(&reader)
        var options = SSHReader(header.kdfOptions)
        let salt = try options.readString()
        let rounds = try options.readUInt32()
        _ = try reader.readString()
        let section = try OpenSSHPrivateKey.decrypt(
            try reader.readString(), trailing: [], header: header, passphrase: Fixtures.passphrase)
        let check = section.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }

        let key = try OpenSSHPrivateKey.parse(fixture.privateKey, passphrase: Fixtures.passphrase)
        let exported = try OpenSSHPrivateKey.serialize(
            key, comment: nil,
            encryption: .init(passphrase: Fixtures.passphrase, salt: salt, rounds: rounds), check: check)
        #expect(try OpenSSHPrivateKey.decodeArmor(string(exported)) == original)
    }

    @Test func anEmptyPassphraseOrTooManyRoundsAreRefused() {
        let key = SSHPrivateKey.generateEd25519(comment: "k")
        #expect(throws: OpenSSHKeyError.emptyPassphrase) {
            try OpenSSHPrivateKey.serialize(key, passphrase: "")
        }
        #expect(throws: OpenSSHKeyError.kdfRoundsTooHigh(OpenSSHPrivateKey.maximumBcryptRounds + 1)) {
            try OpenSSHPrivateKey.serialize(key, passphrase: "x", rounds: OpenSSHPrivateKey.maximumBcryptRounds + 1)
        }
    }

    @Test(.enabled(if: sshKeygenAvailable, "needs /usr/bin/ssh-keygen"), arguments: keys)
    func sshKeygenOpensTheExportWithThePassphrase(_ key: SSHPrivateKey) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("keystore-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("id")
        try OpenSSHPrivateKey.serialize(key, comment: "export-test", passphrase: "test-only passphrase", rounds: 4)
            .copyData().write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)

        func publicKey(passphrase: String) throws -> (Int32, String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: sshKeygenPath)
            process.arguments = ["-y", "-P", passphrase, "-f", file.path]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = Pipe()
            process.standardInput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return (process.terminationStatus, printed.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let (status, printed) = try publicKey(passphrase: "test-only passphrase")
        #expect(status == 0)
        #expect(printed == key.publicKey.authorizedKeysLine(comment: "export-test"))
        #expect(try publicKey(passphrase: "wrong").0 != 0)
    }

    // MARK: The store

    @Test func theStoreExportsSoftwareKeysOnlyWithAPassphrase() async throws {
        let store = InMemoryKeyStore(secureEnclave: FakeSecureEnclave())
        let ed = try await store.generate(type: .ed25519, name: "phone")
        let text = string(try await store.exportOpenSSHPrivateKey(ed.id, passphrase: "a passphrase"))
        let back = try OpenSSHPrivateKey.parse(text, passphrase: "a passphrase")
        #expect(back.publicKey == ed.publicKey)
        #expect(back.comment == "phone")

        // Moshammer's own import takes the file back.
        let other = InMemoryKeyStore()
        let imported = try await other.importOpenSSHPrivateKey(text, passphrase: "a passphrase", name: nil)
        #expect(imported.fingerprint == ed.fingerprint)

        await #expect(throws: OpenSSHKeyError.emptyPassphrase) {
            try await store.exportOpenSSHPrivateKey(ed.id, passphrase: "")
        }
        let enclave = try await store.generate(type: .ecdsaP256SecureEnclave, name: "enclave")
        await #expect(throws: KeyStoreError.notExportable(enclave.id)) {
            try await store.exportOpenSSHPrivateKey(enclave.id, passphrase: "a passphrase")
        }
    }

    // MARK: The passphrase and the file name

    @Test func thePassphraseRules() {
        #expect(KeyExportPassphrase.problem("", confirmation: "") == .tooShort)
        #expect(KeyExportPassphrase.problem("1234567", confirmation: "1234567") == .tooShort)
        #expect(KeyExportPassphrase.problem("12345678", confirmation: "1234567") == .mismatch)
        #expect(KeyExportPassphrase.problem("12345678", confirmation: "12345678") == nil)
        // Characters, not bytes: eight umlauts are long enough.
        #expect(KeyExportPassphrase.problem("ääääääää", confirmation: "ääääääää") == nil)
        #expect(KeyExportPassphrase.minimumLength == 8)
    }

    @Test func theFileName() {
        #expect(KeyExportPassphrase.fileName(type: .ed25519, name: "moshammer-iphone") == "id_ed25519_moshammer-iphone")
        #expect(KeyExportPassphrase.fileName(type: .ecdsaP256, name: "work laptop/2") == "id_ecdsa_work-laptop-2")
        #expect(KeyExportPassphrase.fileName(type: .ed25519, name: "me@phone") == "id_ed25519_me-phone")
        #expect(KeyExportPassphrase.fileName(type: .ed25519, name: " ../ ") == "id_ed25519")
        #expect(KeyExportPassphrase.fileName(type: .ed25519, name: "Ökö") == "id_ed25519_k")
    }

    private func string(_ bytes: SecretBytes) -> String {
        bytes.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
    }
}
