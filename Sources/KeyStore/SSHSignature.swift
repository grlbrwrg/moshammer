import Crypto
import Foundation

/// A P-256 ECDSA signature as returned by a signing primitive.
public enum ECDSASignatureBytes: Sendable {
    /// 64 bytes: `r‖s`, each a 32-byte big-endian integer (CryptoKit `rawRepresentation`).
    case raw(Data)
    /// ASN.1 DER `SEQUENCE { INTEGER r, INTEGER s }` (CryptoKit `derRepresentation`, `SecKeyCreateSignature`).
    case der(Data)
}

/// Builders for SSH signature blobs (`string algorithm, string signature`).
public enum SSHSignature {
    /// `ssh-ed25519` signature blob (RFC 8709 §6) from a 64-byte Ed25519 signature.
    public static func ed25519Blob(signature: Data) throws -> Data {
        guard signature.count == 64 else { throw KeyStoreError.invalidSignature }
        var writer = SSHWriter()
        writer.writeString(SSHPublicKeyAlgorithm.ed25519.sshName)
        writer.writeString(signature)
        return writer.data
    }

    /// `ecdsa-sha2-nistp256` signature blob (RFC 5656 §3.1.2): the signature field is
    /// `mpint r, mpint s`, with leading zeros stripped and a zero byte added when the high bit is set.
    public static func ecdsaP256Blob(_ signature: ECDSASignatureBytes) throws -> Data {
        let raw: Data
        switch signature {
        case .raw(let data):
            guard data.count == 64 else { throw KeyStoreError.invalidSignature }
            raw = data
        case .der(let data):
            guard let parsed = try? P256.Signing.ECDSASignature(derRepresentation: data) else {
                throw KeyStoreError.invalidSignature
            }
            raw = parsed.rawRepresentation
        }
        let bytes = Array(raw)
        var inner = SSHWriter()
        inner.writeMPInt(unsigned: bytes[0..<32])
        inner.writeMPInt(unsigned: bytes[32..<64])
        var writer = SSHWriter()
        writer.writeString(SSHPublicKeyAlgorithm.ecdsaP256.sshName)
        writer.writeString(inner.bytes)
        return writer.data
    }
}
