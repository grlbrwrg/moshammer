import Crypto
import Foundation

/// A server host key as presented during key exchange.
public struct SSHHostKey: Sendable, Hashable, Codable {
    /// The SSH key type, e.g. `ssh-ed25519` or `ecdsa-sha2-nistp256`.
    public var keyType: String
    /// The raw public key blob in SSH wire format (what `known_hosts` stores base64-encoded).
    public var blob: Data

    public init(keyType: String, blob: Data) {
        self.keyType = keyType
        self.blob = blob
    }

    /// Parses `"<type> <base64>[ comment]"` (one `authorized_keys` / `.pub` line).
    public init?(openSSH line: String) {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else { return nil }
        self.init(keyType: String(parts[0]), blob: blob)
    }

    /// The OpenSSH-style fingerprint: `SHA256:` followed by unpadded base64 of SHA-256(blob).
    public var fingerprintSHA256: String {
        let digest = Data(SHA256.hash(data: self.blob))
        let base64 = digest.base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
        return "SHA256:" + base64
    }

    /// What to run on the server to see this key's fingerprint, for the usual place of
    /// OpenSSH's host keys; `nil` for a key type without a usual file name.
    public var fingerprintCommand: String? {
        let name: String
        if self.keyType == "ssh-ed25519" {
            name = "ed25519"
        } else if self.keyType.hasPrefix("ecdsa-sha2-") {
            name = "ecdsa"
        } else {
            return nil
        }
        return "ssh-keygen -lf /etc/ssh/ssh_host_\(name)_key.pub"
    }

    /// `"<type> <base64>"`.
    public var openSSHString: String {
        self.keyType + " " + self.blob.base64EncodedString()
    }
}

/// The result of a host key check.
public enum HostKeyVerdict: Sendable, Equatable {
    case accept
    case reject(HostKeyRejection)
}

public enum HostKeyRejection: Sendable, Equatable {
    /// The host is known with a different key. Hard fail.
    case mismatch(knownFingerprints: [String])
    /// The host is unknown and nobody was asked.
    case unknownHost
    /// The host is unknown and the user declined to trust it.
    case declined
    /// The known-hosts store failed.
    case storeFailure(detail: String)
}

/// Decides whether a server's host key is trusted. Called once per connection attempt, after
/// key exchange and before any credentials are sent.
public protocol HostKeyVerifier: Sendable {
    /// - Parameters:
    ///   - host: The host as configured (name or address), not a resolved address.
    ///   - port: The TCP port.
    ///   - key: Key type, raw key blob and (derived) SHA-256 fingerprint.
    func verify(host: String, port: Int, key: SSHHostKey) async -> HostKeyVerdict
}

/// Storage for trusted host keys. Storage-agnostic: the app provides a persistent
/// implementation, tests use ``InMemoryKnownHostsStore``.
public protocol KnownHostsStore: Sendable {
    /// All keys stored for `host` and `port`. Empty when the host is unknown.
    func knownKeys(host: String, port: Int) async throws -> [SSHHostKey]
    /// Stores `key` as trusted for `host` and `port`.
    func add(_ key: SSHHostKey, host: String, port: Int) async throws
    /// Forgets all keys of `host` and `port` (the deliberate step after a mismatch).
    func removeAll(host: String, port: Int) async throws
}

/// The pure known-hosts rule.
public enum KnownHostsCheck: Sendable, Equatable {
    /// The presented key is stored for this host.
    case match
    /// Nothing is stored for this host.
    case unknown
    /// Keys are stored for this host, and the presented key is not one of them. This includes
    /// a different key *type*: the client's algorithm preference is fixed, so a new type means
    /// the server's keys changed.
    case mismatch(knownFingerprints: [String])

    public static func evaluate(known: [SSHHostKey], presented: SSHHostKey) -> KnownHostsCheck {
        if known.isEmpty { return .unknown }
        if known.contains(where: { $0.keyType == presented.keyType && $0.blob == presented.blob }) {
            return .match
        }
        return .mismatch(knownFingerprints: known.map(\.fingerprintSHA256))
    }
}

/// What the user is asked on first contact with a host.
public struct HostKeyPrompt: Sendable, Equatable {
    public var host: String
    public var port: Int
    public var key: SSHHostKey

    public init(host: String, port: Int, key: SSHHostKey) {
        self.host = host
        self.port = port
        self.key = key
    }
}

/// Trust on first use, hard fail on mismatch.
///
/// - Known host, same key: accept.
/// - Known host, different key: reject with `.mismatch`. The decision handler is **not** called;
///   there is no override path here.
/// - Unknown host: the decision handler is called (the UI shows the fingerprint). On `true` the
///   key is stored and accepted, on `false` rejected with `.declined`. Without a handler the
///   verdict is `.unknownHost`.
public struct TrustOnFirstUseVerifier: HostKeyVerifier {
    public typealias Decision = @Sendable (HostKeyPrompt) async -> Bool

    private let store: any KnownHostsStore
    private let decideUnknownHost: Decision?

    public init(store: any KnownHostsStore, decideUnknownHost: Decision?) {
        self.store = store
        self.decideUnknownHost = decideUnknownHost
    }

    public func verify(host: String, port: Int, key: SSHHostKey) async -> HostKeyVerdict {
        let known: [SSHHostKey]
        do {
            known = try await self.store.knownKeys(host: host, port: port)
        } catch {
            return .reject(.storeFailure(detail: "read failed"))
        }

        switch KnownHostsCheck.evaluate(known: known, presented: key) {
        case .match:
            return .accept
        case .mismatch(let fingerprints):
            return .reject(.mismatch(knownFingerprints: fingerprints))
        case .unknown:
            guard let decide = self.decideUnknownHost else { return .reject(.unknownHost) }
            guard await decide(HostKeyPrompt(host: host, port: port, key: key)) else {
                return .reject(.declined)
            }
            do {
                try await self.store.add(key, host: host, port: port)
            } catch {
                return .reject(.storeFailure(detail: "write failed"))
            }
            return .accept
        }
    }
}

/// A known-hosts store that lives in memory (tests, previews).
public actor InMemoryKnownHostsStore: KnownHostsStore {
    private struct Endpoint: Hashable {
        var host: String
        var port: Int
    }

    private var entries: [Endpoint: [SSHHostKey]] = [:]

    public init() {}

    public func knownKeys(host: String, port: Int) -> [SSHHostKey] {
        self.entries[Endpoint(host: host.lowercased(), port: port)] ?? []
    }

    public func add(_ key: SSHHostKey, host: String, port: Int) {
        let endpoint = Endpoint(host: host.lowercased(), port: port)
        var keys = self.entries[endpoint] ?? []
        if !keys.contains(key) { keys.append(key) }
        self.entries[endpoint] = keys
    }

    public func removeAll(host: String, port: Int) {
        self.entries[Endpoint(host: host.lowercased(), port: port)] = nil
    }
}
