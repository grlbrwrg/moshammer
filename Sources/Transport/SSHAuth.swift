import Foundation

/// A user public key in SSH wire format.
public struct SSHUserPublicKey: Sendable, Hashable {
    /// `ssh-ed25519` or `ecdsa-sha2-nistp256`.
    public var keyType: String
    /// The public key blob in SSH wire format (the base64 part of an `authorized_keys` line, decoded).
    public var blob: Data

    public init(keyType: String, blob: Data) {
        self.keyType = keyType
        self.blob = blob
    }

    /// Parses `"<type> <base64>[ comment]"`.
    public init?(openSSH line: String) {
        guard let key = SSHHostKey(openSSH: line) else { return nil }
        self.init(keyType: key.keyType, blob: key.blob)
    }

    public static let ed25519KeyType = "ssh-ed25519"
    public static let ecdsaP256KeyType = "ecdsa-sha2-nistp256"
}

/// Signs SSH user-authentication challenges with a private key that Transport never sees.
///
/// Implementations live outside this module: a Keychain-backed Ed25519 key (KeyStore) or a
/// Secure Enclave P-256 key (app). `sign` may suspend, for example for a Face ID prompt.
public protocol SSHAuthenticator: Sendable {
    /// The public key that is offered to the server.
    var publicKey: SSHUserPublicKey { get }

    /// Signs `challenge` (the RFC 4252 §7 payload, opaque to the signer).
    ///
    /// Returns the **raw** signature:
    /// - `ssh-ed25519`: the 64-byte Ed25519 signature.
    /// - `ecdsa-sha2-nistp256`: ECDSA over SHA-256 as raw `r || s` (64 bytes), i.e.
    ///   `P256.Signing.ECDSASignature.rawRepresentation` in CryptoKit / swift-crypto. This is
    ///   also what a Secure Enclave key produces.
    func sign(_ challenge: Data) async throws -> Data
}

/// A closure-based ``SSHAuthenticator``.
public struct SSHCallbackAuthenticator: SSHAuthenticator {
    public let publicKey: SSHUserPublicKey
    private let signer: @Sendable (Data) async throws -> Data

    public init(publicKey: SSHUserPublicKey, sign: @escaping @Sendable (Data) async throws -> Data) {
        self.publicKey = publicKey
        self.signer = sign
    }

    public func sign(_ challenge: Data) async throws -> Data {
        try await self.signer(challenge)
    }
}

/// Supplies a password when the server asks for one. Returning `nil` skips password
/// authentication (for example the user cancelled the prompt).
public struct SSHPasswordProvider: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let provide: @Sendable () async -> String?

    public init(_ provide: @escaping @Sendable () async -> String?) {
        self.provide = provide
    }

    /// A fixed password. It is held in memory for the lifetime of the configuration.
    public static func fixed(_ password: String) -> SSHPasswordProvider {
        SSHPasswordProvider { password }
    }

    public var description: String { "SSHPasswordProvider(<redacted>)" }
    public var debugDescription: String { self.description }
}

/// One way to authenticate. Methods are tried in the order given in ``SSHConnectionConfig``.
public enum SSHAuthMethod: Sendable {
    case publicKey(any SSHAuthenticator)
    case password(SSHPasswordProvider)
}
