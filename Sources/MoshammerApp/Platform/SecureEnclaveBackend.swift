#if canImport(UIKit)
import CryptoKit
import Foundation
import KeyStore
import Security

/// P-256 signing keys inside the Secure Enclave (ADR 0003).
///
/// - The private key is generated in the enclave and never leaves it. What the key store keeps
///   (in the Keychain) is CryptoKit's `dataRepresentation`: an opaque blob that only this
///   device's enclave can turn back into the key.
/// - Access control: usable while the device is unlocked, this device only, and **no**
///   biometric or passcode check per signature. The app-level lock is the gate.
struct SecureEnclaveBackend: SecureEnclaveP256Backend {
    enum Failure: Error, CustomStringConvertible {
        case accessControl

        var description: String { "The Secure Enclave access rule could not be created." }
    }

    /// `false` on devices and simulators without a Secure Enclave.
    static var isAvailable: Bool { SecureEnclave.isAvailable }

    func generateKey() async throws -> SecureEnclaveKeyHandle {
        guard Self.isAvailable else { throw KeyStoreError.secureEnclaveUnavailable }
        var error: Unmanaged<CFError>?
        guard
            let access = SecAccessControlCreateWithFlags(
                nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage], &error)
        else {
            error?.release()
            throw Failure.accessControl
        }
        let key = try SecureEnclave.P256.Signing.PrivateKey(compactRepresentable: false, accessControl: access)
        return SecureEnclaveKeyHandle(
            handle: SecretBytes(key.dataRepresentation), publicKeyX963: key.publicKey.x963Representation)
    }

    func sign(_ data: Data, handle: SecretBytes) async throws -> ECDSASignatureBytes {
        guard Self.isAvailable else { throw KeyStoreError.secureEnclaveUnavailable }
        let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: handle.copyData())
        // Hashes with SHA-256 inside the enclave call, as `ecdsa-sha2-nistp256` requires.
        return .raw(try key.signature(for: data).rawRepresentation)
    }
}
#endif
