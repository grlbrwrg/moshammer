import Crypto
import Foundation

@testable import Transport

/// Test-only access to the committed, public test keys in `docker/test-keys/`.
///
/// The parser reads only what these files need: unencrypted `openssh-key-v1` files with one
/// Ed25519 or ECDSA P-256 key. The real parser lives in KeyStore.
enum TestKeys {
    static let directory = URL(filePath: #filePath)
        .deletingLastPathComponent()  // TransportTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // repo root
        .appending(path: "docker/test-keys")

    enum PrivateKey {
        // Raw bytes: swift-crypto's key types are not Sendable.
        case ed25519(seed: Data)
        case p256(scalar: Data)
    }

    struct ParseError: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    /// An authenticator that signs through the async callback path, like a Keychain or Secure
    /// Enclave signer would. `calls` counts the signatures.
    static func authenticator(named name: String, calls: Counter? = nil) throws -> SSHCallbackAuthenticator {
        let publicLine = try String(contentsOf: self.directory.appending(path: "\(name).pub"), encoding: .utf8)
        guard let publicKey = SSHUserPublicKey(openSSH: publicLine) else {
            throw ParseError("bad public key file \(name).pub")
        }
        let privateKey = try self.loadPrivateKey(named: name)
        return self.authenticator(publicKey: publicKey, privateKey: privateKey, calls: calls)
    }

    static func authenticator(
        publicKey: SSHUserPublicKey,
        privateKey: PrivateKey,
        calls: Counter? = nil
    ) -> SSHCallbackAuthenticator {
        switch privateKey {
        case .ed25519(let seed):
            return SSHCallbackAuthenticator(publicKey: publicKey) { challenge in
                calls?.increment()
                await Task.yield()  // really asynchronous
                let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
                return try key.signature(for: challenge)
            }
        case .p256(let scalar):
            return SSHCallbackAuthenticator(publicKey: publicKey) { challenge in
                calls?.increment()
                await Task.yield()
                let key = try P256.Signing.PrivateKey(rawRepresentation: scalar)
                return try key.signature(for: challenge).rawRepresentation
            }
        }
    }

    /// A fresh Ed25519 key that no server knows.
    static func unknownEd25519Authenticator(calls: Counter? = nil) -> SSHCallbackAuthenticator {
        let key = Curve25519.Signing.PrivateKey()
        var blob = Data()
        blob.appendSSHString(Data("ssh-ed25519".utf8))
        blob.appendSSHString(key.publicKey.rawRepresentation)
        return self.authenticator(
            publicKey: SSHUserPublicKey(keyType: "ssh-ed25519", blob: blob),
            privateKey: .ed25519(seed: key.rawRepresentation),
            calls: calls
        )
    }

    static func loadPrivateKey(named name: String) throws -> PrivateKey {
        let pem = try String(contentsOf: self.directory.appending(path: name), encoding: .utf8)
        let base64 = pem.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        guard let file = Data(base64Encoded: base64) else { throw ParseError("bad base64") }

        let magic = Data("openssh-key-v1\0".utf8)
        guard file.starts(with: magic) else { throw ParseError("bad magic") }
        var reader = Reader(data: Data(file.dropFirst(magic.count)))
        guard try reader.string() == Data("none".utf8), try reader.string() == Data("none".utf8) else {
            throw ParseError("encrypted keys are not supported by the test parser")
        }
        _ = try reader.string()  // kdf options
        guard try reader.uint32() == 1 else { throw ParseError("expected one key") }
        _ = try reader.string()  // public key blob

        var secret = Reader(data: try reader.string())
        guard try secret.uint32() == secret.uint32() else { throw ParseError("check mismatch") }
        let type = String(decoding: try secret.string(), as: UTF8.self)
        switch type {
        case "ssh-ed25519":
            _ = try secret.string()  // public key
            let seedAndPublic = try secret.string()
            guard seedAndPublic.count == 64 else { throw ParseError("bad ed25519 key length") }
            return .ed25519(seed: Data(seedAndPublic.prefix(32)))
        case "ecdsa-sha2-nistp256":
            _ = try secret.string()  // curve name
            _ = try secret.string()  // public point
            var scalar = try secret.string()  // mpint
            while scalar.count > 32, scalar.first == 0 { scalar = Data(scalar.dropFirst()) }
            if scalar.count < 32 { scalar = Data(repeating: 0, count: 32 - scalar.count) + scalar }
            return .p256(scalar: scalar)
        default:
            throw ParseError("unsupported key type \(type)")
        }
    }

    private struct Reader {
        var data: Data

        mutating func uint32() throws -> UInt32 {
            guard self.data.count >= 4 else { throw ParseError("truncated") }
            let value = self.data.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            self.data = Data(self.data.dropFirst(4))
            return value
        }

        mutating func string() throws -> Data {
            let length = Int(try self.uint32())
            guard self.data.count >= length else { throw ParseError("truncated") }
            let value = Data(self.data.prefix(length))
            self.data = Data(self.data.dropFirst(length))
            return value
        }
    }
}

extension Data {
    mutating func appendSSHString(_ bytes: Data) {
        let length = UInt32(bytes.count)
        self.append(contentsOf: [UInt8(length >> 24), UInt8(length >> 16 & 0xff), UInt8(length >> 8 & 0xff), UInt8(length & 0xff)])
        self.append(bytes)
    }
}
