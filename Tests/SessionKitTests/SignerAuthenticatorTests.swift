import Foundation
import KeyStore
import Testing
import Transport

@testable import SessionKit

@Suite struct SignerAuthenticatorTests {
    private let challenge = Data("session id and userauth request".utf8)

    @Test func ed25519RawSignature() async throws {
        let key = SSHPrivateKey.generateEd25519()
        let authenticator = SignerAuthenticator(key)
        #expect(authenticator.publicKey.keyType == "ssh-ed25519")
        #expect(authenticator.publicKey.blob == key.publicKey.blob)

        let raw = try await authenticator.sign(challenge)
        #expect(raw.count == 64)
        let blob = try SSHSignature.ed25519Blob(signature: raw)
        #expect(key.publicKey.isValidSignature(blob, for: challenge))
    }

    @Test func ecdsaP256RawSignature() async throws {
        // Many keys and signatures, so that r or s with leading zeros or the
        // high bit set (the mpint special cases) are very likely covered.
        for _ in 0..<64 {
            let key = SSHPrivateKey.generateP256()
            let authenticator = SignerAuthenticator(key)
            #expect(authenticator.publicKey.keyType == "ecdsa-sha2-nistp256")
            let raw = try await authenticator.sign(challenge)
            #expect(raw.count == 64)
            let blob = try SSHSignature.ecdsaP256Blob(.raw(raw))
            #expect(key.publicKey.isValidSignature(blob, for: challenge))
        }
    }

    @Test func worksThroughTheKeyStore() async throws {
        let store = StorageBackedKeyStore(storage: InMemorySecretStorage())
        let metadata = try await store.generate(type: .ed25519, name: "moshammer-iphone")
        let authenticator = SignerAuthenticator(try await store.signer(for: metadata.id))
        let raw = try await authenticator.sign(challenge)
        let blob = try SSHSignature.ed25519Blob(signature: raw)
        #expect(metadata.publicKey.isValidSignature(blob, for: challenge))
    }

    @Test func rejectsMalformedBlobs() {
        #expect(throws: SignerAuthenticator.BridgeError.malformedSignature) {
            try SignerAuthenticator.rawSignature(fromBlob: Data([0, 0, 0, 9, 1]), algorithm: .ed25519)
        }
        // Right shape, wrong algorithm name.
        let key = SSHPrivateKey.generateEd25519()
        let blob = try? key.sshSignature(for: challenge)
        #expect(throws: SignerAuthenticator.BridgeError.malformedSignature) {
            try SignerAuthenticator.rawSignature(fromBlob: blob ?? Data(), algorithm: .ecdsaP256)
        }
    }
}
