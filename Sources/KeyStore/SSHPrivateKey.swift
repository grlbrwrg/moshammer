import Crypto
import Foundation

/// A software private key held in process memory (Ed25519 or ECDSA P-256).
///
/// Secure Enclave keys are not represented by this type: their private half never leaves the
/// enclave (see `SecureEnclaveP256Backend` and `ECDSAP256Signer`).
///
/// `description`, `debugDescription` and the mirror are redacted.
public struct SSHPrivateKey: Sendable {
    /// The algorithm-specific private bytes: Ed25519 seed or P-256 scalar (32 bytes each).
    /// Crypto library key objects are rebuilt from these on use (they are not `Sendable`).
    let secret: SecretBytes
    public let algorithm: SSHPublicKeyAlgorithm
    public let publicKey: SSHPublicKey
    /// The OpenSSH comment (from the file, or set by the caller). Not secret.
    public var comment: String

    init(ed25519 key: Curve25519.Signing.PrivateKey, comment: String) {
        var raw = Array(key.rawRepresentation)
        secret = SecretBytes(consuming: &raw)
        algorithm = .ed25519
        publicKey = SSHPublicKey(key.publicKey)
        self.comment = comment
    }

    init(p256 key: P256.Signing.PrivateKey, comment: String) {
        var raw = Array(key.rawRepresentation)
        secret = SecretBytes(consuming: &raw)
        algorithm = .ecdsaP256
        publicKey = SSHPublicKey(key.publicKey)
        self.comment = comment
    }

    // MARK: Generation and raw import

    public static func generateEd25519(comment: String = "") -> SSHPrivateKey {
        SSHPrivateKey(ed25519: Curve25519.Signing.PrivateKey(), comment: comment)
    }

    public static func generateP256(comment: String = "") -> SSHPrivateKey {
        SSHPrivateKey(p256: P256.Signing.PrivateKey(), comment: comment)
    }

    /// From a 32-byte Ed25519 seed (RFC 8032 private key).
    public init(ed25519Seed seed: SecretBytes, comment: String = "") throws {
        guard seed.count == 32,
              let key = seed.withUnsafeBytes({ try? Curve25519.Signing.PrivateKey(rawRepresentation: $0) })
        else { throw OpenSSHKeyError.malformed("invalid Ed25519 seed") }
        self.init(ed25519: key, comment: comment)
    }

    /// From a 32-byte big-endian P-256 private scalar.
    public init(p256Scalar scalar: SecretBytes, comment: String = "") throws {
        guard scalar.count == 32,
              let key = scalar.withUnsafeBytes({ try? P256.Signing.PrivateKey(rawRepresentation: $0) })
        else { throw OpenSSHKeyError.malformed("invalid P-256 private key") }
        self.init(p256: key, comment: comment)
    }

    // MARK: Properties

    /// The matching `SSHKeyType` for a software key.
    public var keyType: SSHKeyType {
        switch algorithm {
        case .ed25519: .ed25519
        case .ecdsaP256: .ecdsaP256
        }
    }

    /// The raw private bytes for persistence: the Ed25519 seed or the P-256 scalar (32 bytes).
    public var rawPrivateKey: SecretBytes { secret }

    // MARK: Signing

    /// Signs `data` and returns the SSH signature blob (`string algorithm, string signature`).
    /// For ECDSA the data is hashed with SHA-256 as `ecdsa-sha2-nistp256` requires.
    public func sshSignature(for data: Data) throws -> Data {
        switch algorithm {
        case .ed25519:
            let key = try secret.withUnsafeBytes { try Curve25519.Signing.PrivateKey(rawRepresentation: $0) }
            return try SSHSignature.ed25519Blob(signature: Data(key.signature(for: data)))
        case .ecdsaP256:
            let key = try secret.withUnsafeBytes { try P256.Signing.PrivateKey(rawRepresentation: $0) }
            return try SSHSignature.ecdsaP256Blob(.raw(key.signature(for: data).rawRepresentation))
        }
    }
}

extension SSHPrivateKey: SSHSigner {
    public func sign(_ data: Data) async throws -> Data {
        try sshSignature(for: data)
    }
}

extension SSHPrivateKey: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "SSHPrivateKey(\(algorithm.sshName), <redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
