import Crypto
import Foundation

/// Public key algorithms as they appear on the SSH wire.
public enum SSHPublicKeyAlgorithm: String, Sendable, Hashable, Codable, CaseIterable {
    case ed25519 = "ssh-ed25519"
    case ecdsaP256 = "ecdsa-sha2-nistp256"

    /// The SSH algorithm identifier (`ssh-ed25519`, `ecdsa-sha2-nistp256`).
    public var sshName: String { rawValue }
}

/// An SSH public key in wire format (RFC 4253 §6.6, RFC 8709 for Ed25519, RFC 5656 for ECDSA).
public struct SSHPublicKey: Sendable, Hashable, Codable {
    public let algorithm: SSHPublicKeyAlgorithm
    /// The SSH wire-format public key blob (what `authorized_keys` base64-encodes).
    public let blob: Data
    /// Algorithm-specific key bytes: 32-byte Ed25519 key or 65-byte uncompressed P-256 point.
    let keyBytes: [UInt8]

    static let p256CurveName = "nistp256"

    public init(_ key: Curve25519.Signing.PublicKey) {
        let raw = Array(key.rawRepresentation)
        var writer = SSHWriter()
        writer.writeString(SSHPublicKeyAlgorithm.ed25519.sshName)
        writer.writeString(raw)
        algorithm = .ed25519
        blob = writer.data
        keyBytes = raw
    }

    public init(_ key: P256.Signing.PublicKey) {
        let point = Array(key.x963Representation)
        var writer = SSHWriter()
        writer.writeString(SSHPublicKeyAlgorithm.ecdsaP256.sshName)
        writer.writeString(Self.p256CurveName)
        writer.writeString(point)
        algorithm = .ecdsaP256
        blob = writer.data
        keyBytes = point
    }

    /// From an uncompressed (`04‖X‖Y`, 65 bytes) P-256 point, e.g. a Secure Enclave key's
    /// `publicKey.x963Representation`.
    public init(p256X963 point: Data) throws {
        guard let key = try? P256.Signing.PublicKey(x963Representation: point) else {
            throw OpenSSHKeyError.malformed("invalid P-256 public key")
        }
        self.init(key)
    }

    /// Parses and validates a wire-format public key blob.
    public init(blob: Data) throws {
        var reader = SSHReader(blob)
        let name = try reader.readUTF8String()
        switch name {
        case SSHPublicKeyAlgorithm.ed25519.sshName:
            let raw = try reader.readString()
            guard reader.isAtEnd, let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else {
                throw OpenSSHKeyError.malformed("invalid ssh-ed25519 public key")
            }
            self.init(key)
        case SSHPublicKeyAlgorithm.ecdsaP256.sshName:
            let curve = try reader.readUTF8String()
            let point = try reader.readString()
            guard curve == Self.p256CurveName, reader.isAtEnd,
                  let key = try? P256.Signing.PublicKey(x963Representation: point)
            else {
                throw OpenSSHKeyError.malformed("invalid ecdsa-sha2-nistp256 public key")
            }
            self.init(key)
        default:
            throw Self.unsupported(name)
        }
        guard self.blob == blob else { throw OpenSSHKeyError.malformed("non-canonical public key blob") }
    }

    /// Parses an `authorized_keys` / `.pub` line: `<type> <base64> [comment]`. Options before
    /// the type (e.g. `from="…"`) are not supported.
    public init(authorizedKeysLine line: String) throws {
        let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard fields.count >= 2, let blob = Data(base64Encoded: fields[1]) else {
            throw OpenSSHKeyError.malformed("invalid authorized_keys line")
        }
        try self.init(blob: blob)
        guard algorithm.sshName == fields[0] else {
            throw OpenSSHKeyError.malformed("key type does not match key data")
        }
    }

    static func unsupported(_ name: String) -> OpenSSHKeyError {
        name == "ssh-rsa" || name.hasPrefix("rsa-sha2-") ? .rsaNotSupported : .unsupportedKeyType(name)
    }

    /// The `authorized_keys` line, e.g. `ssh-ed25519 AAAAC3Nz… comment`. Line breaks in the
    /// comment are replaced with spaces so the result is always a single line.
    public func authorizedKeysLine(comment: String? = nil) -> String {
        var line = "\(algorithm.sshName) \(blob.base64EncodedString())"
        if let comment {
            let cleaned = comment.map { $0.isNewline ? " " : String($0) }.joined()
                .trimmingCharacters(in: .whitespaces)
            if !cleaned.isEmpty { line += " \(cleaned)" }
        }
        return line
    }

    /// The fingerprint as `ssh-keygen -l` prints it: `SHA256:` + unpadded base64 of SHA-256(blob).
    public var fingerprintSHA256: String {
        let digest = Data(SHA256.hash(data: blob))
        var base64 = digest.base64EncodedString()
        while base64.hasSuffix("=") { base64.removeLast() }
        return "SHA256:\(base64)"
    }

    /// Verifies an SSH signature blob (`string algorithm, string signature`) over `data`.
    public func isValidSignature(_ signatureBlob: Data, for data: Data) -> Bool {
        var reader = SSHReader(signatureBlob)
        guard let name = try? reader.readUTF8String(), name == algorithm.sshName,
              let signature = try? reader.readString(), reader.isAtEnd
        else { return false }
        switch algorithm {
        case .ed25519:
            guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyBytes) else { return false }
            return key.isValidSignature(signature, for: data)
        case .ecdsaP256:
            var inner = SSHReader(signature)
            guard let r = try? inner.readUnsignedMPInt(width: 32),
                  let s = try? inner.readUnsignedMPInt(width: 32), inner.isAtEnd,
                  let ecdsa = try? P256.Signing.ECDSASignature(rawRepresentation: r + s),
                  let key = try? P256.Signing.PublicKey(x963Representation: keyBytes)
            else { return false }
            return key.isValidSignature(ecdsa, for: data)
        }
    }

    // Codable as the blob only; decoding re-validates it.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        try self.init(blob: try container.decode(Data.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(blob)
    }

    public static func == (lhs: SSHPublicKey, rhs: SSHPublicKey) -> Bool { lhs.blob == rhs.blob }
    public func hash(into hasher: inout Hasher) { hasher.combine(blob) }
}

extension SSHPublicKey: CustomStringConvertible {
    public var description: String { "SSHPublicKey(\(algorithm.sshName) \(fingerprintSHA256))" }
}
