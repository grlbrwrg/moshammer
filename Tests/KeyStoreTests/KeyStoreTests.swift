import Crypto
import Foundation
import Testing
@testable import KeyStore

/// Software stand-in for the app's Secure Enclave backend: the "handle" is the raw scalar here,
/// which the real enclave would never reveal. Signs via a raw-signature closure path and
/// returns DER to exercise the conversion.
actor FakeSecureEnclave: SecureEnclaveP256Backend {
    private(set) var signCount = 0

    func generateKey() async throws -> SecureEnclaveKeyHandle {
        let key = P256.Signing.PrivateKey()
        return SecureEnclaveKeyHandle(handle: SecretBytes(key.rawRepresentation), publicKeyX963: key.publicKey.x963Representation)
    }

    func sign(_ data: Data, handle: SecretBytes) async throws -> ECDSASignatureBytes {
        signCount += 1
        let key = try handle.withUnsafeBytes { try P256.Signing.PrivateKey(rawRepresentation: $0) }
        return .der(try key.signature(for: data).derRepresentation)
    }
}

@Suite struct KeyStoreTests {
    let message = Data("ssh userauth payload".utf8)

    @Test func generateListRenameDelete() async throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let store = InMemoryKeyStore(now: { date })
        #expect(try await store.list().isEmpty)

        let ed = try await store.generate(type: .ed25519, name: "iPhone")
        let p256 = try await store.generate(type: .ecdsaP256, name: "software p256")
        #expect(try await store.list().map(\.id) == [ed.id, p256.id])
        #expect(ed.createdAt == date)
        #expect(ed.type == .ed25519 && ed.publicKey.algorithm == .ed25519)
        #expect(ed.authorizedKeysLine.hasPrefix("ssh-ed25519 AAAA"))
        #expect(ed.authorizedKeysLine.hasSuffix(" iPhone"))
        #expect(ed.fingerprint == ed.publicKey.fingerprintSHA256)
        #expect(ed.publicKeyBlob == ed.publicKey.blob)

        let renamed = try await store.rename(ed.id, to: "Alice's iPhone")
        #expect(renamed.name == "Alice's iPhone")
        #expect(try await store.metadata(for: ed.id).name == "Alice's iPhone")
        #expect(try await store.publicKey(for: ed.id) == ed.publicKey)

        try await store.delete(ed.id)
        #expect(try await store.list().map(\.id) == [p256.id])
        await #expect(throws: KeyStoreError.keyNotFound(ed.id)) { try await store.publicKey(for: ed.id) }
        await #expect(throws: KeyStoreError.keyNotFound(ed.id)) { try await store.delete(ed.id) }
    }

    @Test(arguments: [SSHKeyType.ed25519, .ecdsaP256])
    func softwareKeysSign(_ type: SSHKeyType) async throws {
        let store = InMemoryKeyStore()
        let entry = try await store.generate(type: type, name: "k")
        let blob = try await store.sign(message, with: entry.id)
        #expect(entry.publicKey.isValidSignature(blob, for: message))
        let signer = try await store.signer(for: entry.id)
        #expect(signer.publicKey == entry.publicKey)
        #expect(entry.publicKey.isValidSignature(try await signer.sign(message), for: message))
    }

    @Test func importFixturesAndExport() async throws {
        let store = InMemoryKeyStore()
        let ed = try await store.importOpenSSHPrivateKey(Fixtures.ed25519CTR.privateKey, passphrase: Fixtures.passphrase)
        #expect(ed.name == "test-only-ed25519-ctr")
        #expect(ed.authorizedKeysLine == Fixtures.ed25519CTR.publicKeyLine)
        #expect(ed.fingerprint == Fixtures.ed25519CTR.fingerprint)

        let ecdsa = try await store.importOpenSSHPrivateKey(Fixtures.ecdsaPlain.privateKey, passphrase: nil, name: "work")
        #expect(ecdsa.type == .ecdsaP256)
        #expect(ecdsa.name == "work")
        #expect(ecdsa.fingerprint == Fixtures.ecdsaPlain.fingerprint)

        let exported = try await store.exportOpenSSHPrivateKey(ed.id, passphrase: "test-passphrase")
        let text = exported.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
        let reimported = try OpenSSHPrivateKey.parse(text, passphrase: "test-passphrase")
        #expect(reimported.publicKey == ed.publicKey)
        #expect(reimported.comment == ed.name)

        await #expect(throws: OpenSSHKeyError.wrongPassphrase) {
            try await store.importOpenSSHPrivateKey(Fixtures.ecdsaCTR.privateKey, passphrase: "nope")
        }
        await #expect(throws: OpenSSHKeyError.rsaNotSupported) {
            try await store.importOpenSSHPrivateKey(Fixtures.rsaPlain.privateKey)
        }
        #expect(try await store.list().count == 2)
    }

    @Test func secureEnclaveKeysSignThroughBackendAndAreNotExportable() async throws {
        let enclave = FakeSecureEnclave()
        let store = InMemoryKeyStore(secureEnclave: enclave)
        let entry = try await store.generate(type: .ecdsaP256SecureEnclave, name: "enclave")
        #expect(entry.type == .ecdsaP256SecureEnclave)
        #expect(entry.authorizedKeysLine.hasPrefix("ecdsa-sha2-nistp256 "))
        let blob = try await store.sign(message, with: entry.id)
        #expect(entry.publicKey.isValidSignature(blob, for: message))
        #expect(await enclave.signCount == 1)
        await #expect(throws: KeyStoreError.notExportable(entry.id)) {
            try await store.exportOpenSSHPrivateKey(entry.id, passphrase: "test-passphrase")
        }
    }

    @Test func secureEnclaveRequiresBackend() async {
        let store = InMemoryKeyStore()
        await #expect(throws: KeyStoreError.secureEnclaveUnavailable) {
            try await store.generate(type: .ecdsaP256SecureEnclave, name: "x")
        }
    }

    @Test func ecdsaSignerWrapsRawClosure() async throws {
        let key = P256.Signing.PrivateKey()
        let scalar = SecretBytes(key.rawRepresentation)
        let signer = try ECDSAP256Signer(publicKey: SSHPublicKey(key.publicKey)) { data in
            let key = try scalar.withUnsafeBytes { try P256.Signing.PrivateKey(rawRepresentation: $0) }
            return .raw(try key.signature(for: data).rawRepresentation)
        }
        #expect(signer.publicKey.isValidSignature(try await signer.sign(message), for: message))
        #expect(throws: OpenSSHKeyError.self) {
            try ECDSAP256Signer(publicKey: SSHPublicKey(Curve25519.Signing.PrivateKey().publicKey)) { _ in .raw(Data()) }
        }
    }

    @Test func storageBackedStorePersistsAcrossInstances() async throws {
        let storage = InMemorySecretStorage()
        let first = StorageBackedKeyStore(storage: storage)
        let entry = try await first.generate(type: .ed25519, name: "persisted")
        #expect(await storage.accounts == ["index.v1", "key.\(entry.id.rawValue)"])

        let second = StorageBackedKeyStore(storage: storage)
        #expect(try await second.list() == [entry])
        #expect(entry.publicKey.isValidSignature(try await second.sign(message, with: entry.id), for: message))

        // Stored secret is just the 32-byte seed; the index holds no private bytes.
        let secret = try #require(await storage.data(for: "key.\(entry.id.rawValue)"))
        #expect(secret.count == 32)
        let index = try #require(await storage.data(for: "index.v1"))
        #expect(index.range(of: secret) == nil)

        try await second.delete(entry.id)
        #expect(await storage.accounts == ["index.v1"])
    }

    @Test func corruptedSecretIsReported() async throws {
        let storage = InMemorySecretStorage()
        let store = StorageBackedKeyStore(storage: storage)
        let entry = try await store.generate(type: .ed25519, name: "k")
        await storage.setData(Data(repeating: 7, count: 32), for: "key.\(entry.id.rawValue)")
        await #expect(throws: KeyStoreError.corruptedSecret(entry.id)) { try await store.sign(message, with: entry.id) }
        await storage.setData(Data("garbage".utf8), for: "index.v1")
        await #expect(throws: KeyStoreError.corruptedIndex) { try await store.list() }
    }
}

@Suite struct RedactionTests {
    @Test func secretBytesNeverPrintContents() {
        let secret = SecretBytes([0xDE, 0xAD, 0xBE, 0xEF])
        for text in ["\(secret)", String(describing: secret), String(reflecting: secret), dumped(secret)] {
            #expect(!text.contains("222"))  // 0xDE
            #expect(!text.lowercased().contains("de"))
            #expect(text.contains("redacted") || text.contains("SecretBytes"))
        }
    }

    @Test func privateKeyNeverPrintsContents() throws {
        let key = try OpenSSHPrivateKey.parse(Fixtures.ed25519Plain.privateKey)
        let seedHex = key.rawPrivateKey.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
        let seedFirstByte = key.rawPrivateKey.withUnsafeBytes { String($0[0]) }
        for text in ["\(key)", String(reflecting: key), dumped(key)] {
            #expect(text.contains("redacted"))
            #expect(!text.contains(seedHex))
            #expect(!text.contains("[\(seedFirstByte),"))
        }
    }

    private func dumped(_ value: Any) -> String {
        var output = ""
        dump(value, to: &output)
        return output
    }
}
