import Crypto
import Foundation

// MARK: - Model

/// Stable identifier of a stored key (referenced from host profiles as the "key ref").
public struct SSHKeyID: RawRepresentable, Sendable, Hashable, Codable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

    /// A new random identifier.
    public init() { rawValue = UUID().uuidString.lowercased() }

    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// How a key is held.
public enum SSHKeyType: String, Sendable, Hashable, Codable, CaseIterable {
    /// Software Ed25519; the 32-byte seed is stored in `SecretStorage`.
    case ed25519
    /// P-256 key generated inside the Secure Enclave; only an opaque, device-bound handle is
    /// stored, and signing goes through `SecureEnclaveP256Backend`.
    case ecdsaP256SecureEnclave
    /// Software P-256 (e.g. an imported `ecdsa-sha2-nistp256` key); the scalar is stored.
    case ecdsaP256

    public var algorithm: SSHPublicKeyAlgorithm {
        switch self {
        case .ed25519: .ed25519
        case .ecdsaP256SecureEnclave, .ecdsaP256: .ecdsaP256
        }
    }

    /// Whether the private key can be exported (Secure Enclave keys cannot).
    public var isExportable: Bool { self != .ecdsaP256SecureEnclave }
}

/// Non-secret description of a stored key.
public struct SSHKeyMetadata: Sendable, Hashable, Codable, Identifiable {
    public let id: SSHKeyID
    /// User-visible label; also used as the comment of the `authorized_keys` line.
    public var name: String
    public let type: SSHKeyType
    public let createdAt: Date
    public let publicKey: SSHPublicKey

    public init(id: SSHKeyID, name: String, type: SSHKeyType, createdAt: Date, publicKey: SSHPublicKey) {
        self.id = id
        self.name = name
        self.type = type
        self.createdAt = createdAt
        self.publicKey = publicKey
    }

    /// SSH wire-format public key blob.
    public var publicKeyBlob: Data { publicKey.blob }
    /// `ssh-ed25519 AAAA… name` / `ecdsa-sha2-nistp256 AAAA… name`.
    public var authorizedKeysLine: String { publicKey.authorizedKeysLine(comment: name) }
    /// `SHA256:…` as printed by `ssh-keygen -l`.
    public var fingerprint: String { publicKey.fingerprintSHA256 }
}

// MARK: - Signing abstraction

/// Produces SSH signature blobs for one key. The SSH client only needs this.
public protocol SSHSigner: Sendable {
    var publicKey: SSHPublicKey { get }
    /// Signs `data` (the full message, not a digest) and returns the SSH signature blob
    /// (`string algorithm, string signature`).
    func sign(_ data: Data) async throws -> Data
}

/// An `ecdsa-sha2-nistp256` signer built from a raw ECDSA primitive. This is how a Secure
/// Enclave key is used: the app supplies a closure around
/// `SecureEnclave.P256.Signing.PrivateKey.signature(for:)` (which hashes with SHA-256), and
/// this type turns its output into the SSH signature blob. The private key never leaves the
/// enclave.
public struct ECDSAP256Signer: SSHSigner {
    public let publicKey: SSHPublicKey
    private let rawSign: @Sendable (Data) async throws -> ECDSASignatureBytes

    /// - Parameters:
    ///   - publicKey: must be an `ecdsa-sha2-nistp256` key.
    ///   - rawSign: signs the *message* with ECDSA P-256 over SHA-256 and returns `r‖s` or DER.
    public init(publicKey: SSHPublicKey, rawSign: @escaping @Sendable (Data) async throws -> ECDSASignatureBytes) throws {
        guard publicKey.algorithm == .ecdsaP256 else {
            throw OpenSSHKeyError.unsupportedKeyType(publicKey.algorithm.sshName)
        }
        self.publicKey = publicKey
        self.rawSign = rawSign
    }

    public func sign(_ data: Data) async throws -> Data {
        try SSHSignature.ecdsaP256Blob(await rawSign(data))
    }
}

/// Secure Enclave operations, implemented by the app target (CryptoKit `SecureEnclave.P256`).
/// Linux builds and tests use a software stand-in.
public protocol SecureEnclaveP256Backend: Sendable {
    /// Creates a new non-exportable key and returns its opaque handle (CryptoKit
    /// `dataRepresentation`, which only this device's enclave can use) and its public key.
    func generateKey() async throws -> SecureEnclaveKeyHandle
    /// Signs `data` (hashing with SHA-256) with the key identified by `handle`.
    func sign(_ data: Data, handle: SecretBytes) async throws -> ECDSASignatureBytes
}

public struct SecureEnclaveKeyHandle: Sendable {
    public let handle: SecretBytes
    /// Uncompressed public point (`x963Representation`, 65 bytes).
    public let publicKeyX963: Data

    public init(handle: SecretBytes, publicKeyX963: Data) {
        self.handle = handle
        self.publicKeyX963 = publicKeyX963
    }
}

// MARK: - KeyStore

/// Persistent collection of SSH keys.
public protocol KeyStore: Sendable {
    func list() async throws -> [SSHKeyMetadata]
    func metadata(for id: SSHKeyID) async throws -> SSHKeyMetadata
    /// Generates a new key of `type` (Secure Enclave keys need a backend).
    func generate(type: SSHKeyType, name: String) async throws -> SSHKeyMetadata
    /// Stores an existing software key. `name` defaults to the key's comment.
    func add(_ key: SSHPrivateKey, name: String?) async throws -> SSHKeyMetadata
    /// Parses an OpenSSH private key file (decrypting it with `passphrase` when needed) and
    /// stores it. The key is stored unencrypted-at-rest in `SecretStorage` (the Keychain).
    func importOpenSSHPrivateKey(_ text: String, passphrase: String?, name: String?) async throws -> SSHKeyMetadata
    func delete(_ id: SSHKeyID) async throws
    func rename(_ id: SSHKeyID, to name: String) async throws -> SSHKeyMetadata
    func publicKey(for id: SSHKeyID) async throws -> SSHPublicKey
    /// Signs `data` and returns the SSH signature blob.
    func sign(_ data: Data, with id: SSHKeyID) async throws -> Data
    /// A signer bound to one key, for handing to the SSH client.
    func signer(for id: SSHKeyID) async throws -> any SSHSigner
    /// The key as an OpenSSH private key file encrypted with `passphrase` (aes256-ctr,
    /// bcrypt), named after the key. There is no unencrypted export (ADR 0030).
    /// Throws `notExportable` for Secure Enclave keys, `OpenSSHKeyError.emptyPassphrase`.
    func exportOpenSSHPrivateKey(_ id: SSHKeyID, passphrase: String) async throws -> SecretBytes
}

extension KeyStore {
    public func add(_ key: SSHPrivateKey) async throws -> SSHKeyMetadata {
        try await add(key, name: nil)
    }

    public func importOpenSSHPrivateKey(_ text: String, passphrase: String? = nil) async throws -> SSHKeyMetadata {
        try await importOpenSSHPrivateKey(text, passphrase: passphrase, name: nil)
    }

    public func publicKey(for id: SSHKeyID) async throws -> SSHPublicKey {
        try await metadata(for: id).publicKey
    }

    public func sign(_ data: Data, with id: SSHKeyID) async throws -> Data {
        try await signer(for: id).sign(data)
    }
}

// MARK: - Secret storage

/// Byte storage for key secrets and the key index, implemented by the app with the Keychain
/// (`kSecClassGenericPassword`, `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`). Accounts
/// are short ASCII strings chosen by the store.
public protocol SecretStorage: Sendable {
    func data(for account: String) async throws -> Data?
    func setData(_ data: Data, for account: String) async throws
    func deleteData(for account: String) async throws
}

/// `SecretStorage` in process memory, for tests and previews.
public actor InMemorySecretStorage: SecretStorage {
    private var entries: [String: Data] = [:]

    public init() {}

    public func data(for account: String) -> Data? { entries[account] }
    public func setData(_ data: Data, for account: String) { entries[account] = data }
    public func deleteData(for account: String) { entries[account] = nil }

    /// The accounts currently stored (test helper).
    public var accounts: [String] { entries.keys.sorted() }
}

/// `KeyStore` on top of any `SecretStorage`.
///
/// Layout: account `index.v1` holds the JSON-encoded `[SSHKeyMetadata]`; account
/// `key.<id>` holds the private bytes (Ed25519 seed, P-256 scalar, or Secure Enclave handle).
public actor StorageBackedKeyStore: KeyStore {
    static let indexAccount = "index.v1"
    static func secretAccount(_ id: SSHKeyID) -> String { "key.\(id.rawValue)" }

    private let storage: any SecretStorage
    private let secureEnclave: (any SecureEnclaveP256Backend)?
    private let now: @Sendable () -> Date

    public init(
        storage: any SecretStorage,
        secureEnclave: (any SecureEnclaveP256Backend)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.storage = storage
        self.secureEnclave = secureEnclave
        self.now = now
    }

    public func list() async throws -> [SSHKeyMetadata] {
        try await loadIndex()
    }

    public func metadata(for id: SSHKeyID) async throws -> SSHKeyMetadata {
        guard let entry = try await loadIndex().first(where: { $0.id == id }) else {
            throw KeyStoreError.keyNotFound(id)
        }
        return entry
    }

    public func generate(type: SSHKeyType, name: String) async throws -> SSHKeyMetadata {
        switch type {
        case .ed25519:
            return try await store(SSHPrivateKey.generateEd25519(comment: name), name: name)
        case .ecdsaP256:
            return try await store(SSHPrivateKey.generateP256(comment: name), name: name)
        case .ecdsaP256SecureEnclave:
            guard let secureEnclave else { throw KeyStoreError.secureEnclaveUnavailable }
            let created = try await secureEnclave.generateKey()
            let publicKey = try SSHPublicKey(p256X963: created.publicKeyX963)
            return try await insert(type: type, name: name, publicKey: publicKey, secret: created.handle)
        }
    }

    public func add(_ key: SSHPrivateKey, name: String?) async throws -> SSHKeyMetadata {
        try await store(key, name: name ?? key.comment)
    }

    public func importOpenSSHPrivateKey(_ text: String, passphrase: String?, name: String?) async throws -> SSHKeyMetadata {
        let key = try OpenSSHPrivateKey.parse(text, passphrase: passphrase)
        return try await store(key, name: name ?? key.comment)
    }

    public func delete(_ id: SSHKeyID) async throws {
        var index = try await loadIndex()
        guard let position = index.firstIndex(where: { $0.id == id }) else { throw KeyStoreError.keyNotFound(id) }
        index.remove(at: position)
        // Index first: a crash in between leaves an orphaned secret, never a dangling entry.
        try await saveIndex(index)
        try await storage.deleteData(for: Self.secretAccount(id))
    }

    public func rename(_ id: SSHKeyID, to name: String) async throws -> SSHKeyMetadata {
        var index = try await loadIndex()
        guard let position = index.firstIndex(where: { $0.id == id }) else { throw KeyStoreError.keyNotFound(id) }
        index[position].name = name
        try await saveIndex(index)
        return index[position]
    }

    public func signer(for id: SSHKeyID) async throws -> any SSHSigner {
        let entry = try await metadata(for: id)
        let secret = try await loadSecret(id)
        switch entry.type {
        case .ed25519, .ecdsaP256:
            return try softwareKey(entry, secret: secret)
        case .ecdsaP256SecureEnclave:
            guard let secureEnclave else { throw KeyStoreError.secureEnclaveUnavailable }
            return try ECDSAP256Signer(publicKey: entry.publicKey) { data in
                try await secureEnclave.sign(data, handle: secret)
            }
        }
    }

    public func exportOpenSSHPrivateKey(_ id: SSHKeyID, passphrase: String) async throws -> SecretBytes {
        let entry = try await metadata(for: id)
        guard entry.type.isExportable else { throw KeyStoreError.notExportable(id) }
        guard !passphrase.isEmpty else { throw OpenSSHKeyError.emptyPassphrase }
        let key = try softwareKey(entry, secret: try await loadSecret(id))
        return try OpenSSHPrivateKey.serialize(key, comment: entry.name, passphrase: passphrase)
    }

    // MARK: Internals

    private func store(_ key: SSHPrivateKey, name: String) async throws -> SSHKeyMetadata {
        try await insert(type: key.keyType, name: name, publicKey: key.publicKey, secret: key.rawPrivateKey)
    }

    private func insert(type: SSHKeyType, name: String, publicKey: SSHPublicKey, secret: SecretBytes) async throws -> SSHKeyMetadata {
        let entry = SSHKeyMetadata(id: SSHKeyID(), name: name, type: type, createdAt: now(), publicKey: publicKey)
        var index = try await loadIndex()
        // Secret first: a crash in between leaves an orphaned secret, never a dangling entry.
        try await storage.setData(secret.copyData(), for: Self.secretAccount(entry.id))
        index.append(entry)
        try await saveIndex(index)
        return entry
    }

    private func softwareKey(_ entry: SSHKeyMetadata, secret: SecretBytes) throws -> SSHPrivateKey {
        let key: SSHPrivateKey
        do {
            switch entry.type {
            case .ed25519: key = try SSHPrivateKey(ed25519Seed: secret, comment: entry.name)
            case .ecdsaP256: key = try SSHPrivateKey(p256Scalar: secret, comment: entry.name)
            case .ecdsaP256SecureEnclave: throw KeyStoreError.notExportable(entry.id)
            }
        } catch let error as KeyStoreError {
            throw error
        } catch {
            throw KeyStoreError.corruptedSecret(entry.id)
        }
        guard key.publicKey == entry.publicKey else { throw KeyStoreError.corruptedSecret(entry.id) }
        return key
    }

    private func loadSecret(_ id: SSHKeyID) async throws -> SecretBytes {
        guard let data = try await storage.data(for: Self.secretAccount(id)) else {
            throw KeyStoreError.corruptedSecret(id)
        }
        return SecretBytes(data)
    }

    private func loadIndex() async throws -> [SSHKeyMetadata] {
        guard let data = try await storage.data(for: Self.indexAccount) else { return [] }
        do {
            return try JSONDecoder().decode([SSHKeyMetadata].self, from: data)
        } catch {
            throw KeyStoreError.corruptedIndex
        }
    }

    private func saveIndex(_ index: [SSHKeyMetadata]) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .deferredToDate
        try await storage.setData(encoder.encode(index), for: Self.indexAccount)
    }
}

/// A `KeyStore` kept entirely in memory (tests, previews). Same behaviour as
/// `StorageBackedKeyStore` over `InMemorySecretStorage`.
public actor InMemoryKeyStore: KeyStore {
    private let base: StorageBackedKeyStore

    public init(secureEnclave: (any SecureEnclaveP256Backend)? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        base = StorageBackedKeyStore(storage: InMemorySecretStorage(), secureEnclave: secureEnclave, now: now)
    }

    public func list() async throws -> [SSHKeyMetadata] { try await base.list() }
    public func metadata(for id: SSHKeyID) async throws -> SSHKeyMetadata { try await base.metadata(for: id) }
    public func generate(type: SSHKeyType, name: String) async throws -> SSHKeyMetadata {
        try await base.generate(type: type, name: name)
    }
    public func add(_ key: SSHPrivateKey, name: String?) async throws -> SSHKeyMetadata {
        try await base.add(key, name: name)
    }
    public func importOpenSSHPrivateKey(_ text: String, passphrase: String?, name: String?) async throws -> SSHKeyMetadata {
        try await base.importOpenSSHPrivateKey(text, passphrase: passphrase, name: name)
    }
    public func delete(_ id: SSHKeyID) async throws { try await base.delete(id) }
    public func rename(_ id: SSHKeyID, to name: String) async throws -> SSHKeyMetadata {
        try await base.rename(id, to: name)
    }
    public func signer(for id: SSHKeyID) async throws -> any SSHSigner { try await base.signer(for: id) }
    public func exportOpenSSHPrivateKey(_ id: SSHKeyID, passphrase: String) async throws -> SecretBytes {
        try await base.exportOpenSSHPrivateKey(id, passphrase: passphrase)
    }
}
