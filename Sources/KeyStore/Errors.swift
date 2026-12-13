/// Errors from parsing or producing OpenSSH key material.
///
/// Associated values and descriptions never contain key bytes or passphrases: `malformed`
/// carries a fixed, hand-written reason; type/cipher/KDF names are the public algorithm
/// identifiers from the file header.
public enum OpenSSHKeyError: Error, Equatable, Sendable, CustomStringConvertible {
    /// Not an `-----BEGIN OPENSSH PRIVATE KEY-----` / `openssh-key-v1` file.
    case notOpenSSHPrivateKey
    /// Structurally invalid file or key data.
    case malformed(String)
    /// The key is encrypted and no passphrase was supplied.
    case passphraseRequired
    /// The check integers did not match after decryption (or the AES-GCM tag failed).
    case wrongPassphrase
    /// RSA keys are a deliberate non-goal of Moshammer.
    case rsaNotSupported
    /// Any other key algorithm (DSA, P-384, P-521, security keys, certificates, …).
    case unsupportedKeyType(String)
    case unsupportedCipher(String)
    case unsupportedKDF(String)
    /// bcrypt rounds above `OpenSSHPrivateKey.maximumBcryptRounds` (protects against files
    /// crafted to hang the device).
    case kdfRoundsTooHigh(UInt32)
    /// Files bundling more than one key are not supported.
    case multipleKeys(Int)
    /// The private key does not match the public key stored next to it.
    case publicKeyMismatch
    /// An export was asked to encrypt with an empty passphrase.
    case emptyPassphrase

    public var description: String {
        switch self {
        case .notOpenSSHPrivateKey:
            "Not an OpenSSH private key (expected \"-----BEGIN OPENSSH PRIVATE KEY-----\")."
        case .malformed(let reason):
            "Malformed OpenSSH key: \(reason)."
        case .passphraseRequired:
            "This key is protected by a passphrase."
        case .wrongPassphrase:
            "Wrong passphrase."
        case .rsaNotSupported:
            "RSA keys are not supported (a deliberate non-goal). Use an Ed25519 or ECDSA P-256 key."
        case .unsupportedKeyType(let type):
            "Unsupported key type \"\(type)\". Supported: ssh-ed25519, ecdsa-sha2-nistp256."
        case .unsupportedCipher(let cipher):
            "Unsupported key encryption cipher \"\(cipher)\". Supported: aes256-ctr, aes256-gcm@openssh.com."
        case .unsupportedKDF(let kdf):
            "Unsupported key derivation function \"\(kdf)\". Supported: bcrypt."
        case .kdfRoundsTooHigh(let rounds):
            "Key derivation rounds (\(rounds)) exceed the supported maximum."
        case .multipleKeys(let count):
            "The file contains \(count) keys; only single-key files are supported."
        case .publicKeyMismatch:
            "The private key does not match its public key."
        case .emptyPassphrase:
            "An exported key needs a passphrase."
        }
    }
}

/// Errors from a `KeyStore`.
public enum KeyStoreError: Error, Equatable, Sendable, CustomStringConvertible {
    case keyNotFound(SSHKeyID)
    /// Generating or using a Secure Enclave key without a `SecureEnclaveP256Backend`.
    case secureEnclaveUnavailable
    /// Secure Enclave keys cannot be exported.
    case notExportable(SSHKeyID)
    /// The stored secret for a key is missing or has the wrong shape.
    case corruptedSecret(SSHKeyID)
    /// The stored key index could not be decoded.
    case corruptedIndex
    /// A signature produced by a hardware backend had the wrong shape.
    case invalidSignature

    public var description: String {
        switch self {
        case .keyNotFound(let id): "No key with id \(id)."
        case .secureEnclaveUnavailable: "Secure Enclave keys are not available here."
        case .notExportable(let id): "Key \(id) is hardware-bound and cannot be exported."
        case .corruptedSecret(let id): "Stored secret for key \(id) is missing or invalid."
        case .corruptedIndex: "The key index is corrupted."
        case .invalidSignature: "The signer returned an invalid ECDSA signature."
        }
    }
}
