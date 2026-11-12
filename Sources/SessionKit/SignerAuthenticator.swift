import Foundation
import KeyStore
import Transport

/// Adapts a KeyStore `SSHSigner` to Transport's `SSHAuthenticator`.
///
/// The two modules speak different signature formats: a signer returns the SSH
/// signature blob (`string algorithm, string signature`), the transport wants
/// the raw signature (64 bytes for Ed25519, `r‖s` for ECDSA P-256) and builds
/// the blob itself.
public struct SignerAuthenticator: SSHAuthenticator {
    public enum BridgeError: Error, Equatable, Sendable {
        /// The signer returned something that is not a signature blob of its
        /// own key type.
        case malformedSignature
    }

    private let signer: any SSHSigner
    public let publicKey: SSHUserPublicKey

    public init(_ signer: any SSHSigner) {
        self.signer = signer
        self.publicKey = SSHUserPublicKey(
            keyType: signer.publicKey.algorithm.sshName, blob: signer.publicKey.blob)
    }

    public func sign(_ challenge: Data) async throws -> Data {
        let blob = try await signer.sign(challenge)
        return try Self.rawSignature(fromBlob: blob, algorithm: signer.publicKey.algorithm)
    }

    /// Unwraps an SSH signature blob into the raw signature.
    static func rawSignature(fromBlob blob: Data, algorithm: SSHPublicKeyAlgorithm) throws -> Data {
        var reader = WireReader(bytes: Array(blob))
        guard let name = reader.readString(), let signature = reader.readString(), reader.isAtEnd,
            name.elementsEqual(algorithm.sshName.utf8)
        else { throw BridgeError.malformedSignature }

        switch algorithm {
        case .ed25519:
            guard signature.count == 64 else { throw BridgeError.malformedSignature }
            return Data(signature)
        case .ecdsaP256:
            // `mpint r, mpint s` → fixed-width r‖s.
            var inner = WireReader(bytes: Array(signature))
            guard let r = inner.readString(), let s = inner.readString(), inner.isAtEnd,
                let fixedR = fixedWidth(r), let fixedS = fixedWidth(s)
            else { throw BridgeError.malformedSignature }
            return Data(fixedR + fixedS)
        }
    }

    /// A non-negative mpint as 32 big-endian bytes.
    private static func fixedWidth(_ mpint: ArraySlice<UInt8>) -> [UInt8]? {
        let magnitude = mpint.drop { $0 == 0 }
        guard magnitude.count <= 32 else { return nil }
        return [UInt8](repeating: 0, count: 32 - magnitude.count) + magnitude
    }
}

/// Just enough of RFC 4251 §5 to read two length-prefixed strings.
private struct WireReader {
    let bytes: [UInt8]
    var offset = 0

    var isAtEnd: Bool { offset == bytes.count }

    mutating func readString() -> ArraySlice<UInt8>? {
        guard bytes.count - offset >= 4 else { return nil }
        let length = bytes[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }
        offset += 4
        guard length <= bytes.count - offset else { return nil }
        defer { offset += length }
        return bytes[offset..<offset + length]
    }
}
