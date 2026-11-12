import Foundation
import KeyStore
import MoshammerConfig

// A copy of config.toml in the Keychain (ADR 0017). Keychain items outlive the app: after
// deleting and reinstalling it, the next launch finds the copy and offers to restore it.
// The config holds no secrets (keys and saved passwords are Keychain items of their own);
// the copy is there for durability, not for secrecy.

/// What is known about the stored copy without reading it.
public struct ConfigBackupMetadata: Codable, Equatable, Sendable {
    public var savedAt: Date
    /// The app version that wrote it ("1.0 (12)").
    public var appVersion: String
    public var profileCount: Int
    public var keyBarCount: Int
    public var gestureMapCount: Int
    public var themeCount: Int
    /// SHA-256 of the stored text (hex).
    public var sha256: String
    public var byteCount: Int
    /// The copy comes with the known hosts (public host keys).
    public var knownHostCount: Int?

    public init(savedAt: Date, appVersion: String, profileCount: Int, keyBarCount: Int, gestureMapCount: Int,
                themeCount: Int, sha256: String, byteCount: Int, knownHostCount: Int? = nil) {
        self.savedAt = savedAt
        self.appVersion = appVersion
        self.profileCount = profileCount
        self.keyBarCount = keyBarCount
        self.gestureMapCount = gestureMapCount
        self.themeCount = themeCount
        self.sha256 = sha256
        self.byteCount = byteCount
        self.knownHostCount = knownHostCount
    }

    public init(text: String, configuration: Configuration, appVersion: String, savedAt: Date, knownHostCount: Int? = nil) {
        self.init(
            savedAt: savedAt, appVersion: appVersion, profileCount: configuration.profiles.count,
            keyBarCount: configuration.keyBars.count, gestureMapCount: configuration.gestureMaps.count,
            themeCount: configuration.themes.count, sha256: ConfigDigest.sha256(text), byteCount: text.utf8.count,
            knownHostCount: knownHostCount)
    }

    /// "2 hosts, 1 key bar, 3 themes".
    public var contentsText: String {
        func count(_ n: Int, _ noun: String) -> String { n == 1 ? "1 \(noun)" : "\(n) \(noun)s" }
        return [count(profileCount, "host"), count(keyBarCount, "key bar"), count(themeCount, "theme")]
            .joined(separator: ", ")
    }
}

/// The pure decisions of the backup.
public enum ConfigBackupPlanner {
    /// A config is a few KiB; anything beyond this is not stored.
    public static let maxBytes = 256 * 1024

    public enum StoreDecision: Equatable, Sendable {
        /// The stored copy already has this text.
        case unchanged
        case store
        case tooLarge(bytes: Int)
    }

    /// Whether `text` (a valid config that was just saved or loaded) goes to the Keychain.
    public static func storeDecision(text: String, existing: ConfigBackupMetadata?) -> StoreDecision {
        let bytes = text.utf8.count
        if bytes > maxBytes { return .tooLarge(bytes: bytes) }
        if let existing, existing.sha256 == ConfigDigest.sha256(text) { return .unchanged }
        return .store
    }

    /// When a load or a save may replace the stored copy.
    ///
    /// After "Start fresh" on the restore screen the old copy is kept (`held`) until the
    /// user saves something: loading the fresh default file at the next launch must not
    /// overwrite it.
    public static func mayStore(held: Bool, isSave: Bool) -> Bool {
        isSave || !held
    }

    public enum LaunchDecision: Equatable, Sendable {
        /// Carry on as always (load the file, or write the defaults).
        case proceed
        /// No config file, but a copy from an earlier installation: ask.
        case offerRestore(ConfigBackupMetadata)
    }

    public static func launchDecision(configFileExists: Bool, backup: ConfigBackupMetadata?) -> LaunchDecision {
        guard !configFileExists, let backup else { return .proceed }
        return .offerRestore(backup)
    }

    public enum RestoreCheck: Equatable, Sendable {
        case valid(LoadedConfig)
        /// The copy does not load in this version of the app (an older or newer schema, or
        /// damage). It can still be saved as a file.
        case invalid(summary: String, issues: [ConfigIssue])
    }

    /// Decodes and validates the stored text exactly like a config file.
    public static func check(_ text: String) -> RestoreCheck {
        do {
            return .valid(try ConfigCodec.decode(text))
        } catch {
            if case .invalid(let issues) = error {
                return .invalid(summary: "The backup has problems and cannot be restored as it is.", issues: issues)
            }
            return .invalid(summary: error.description, issues: [])
        }
    }

    /// The file an unusable backup is saved to, in the app's Documents folder.
    public static let rescueFileName = "config.restored.toml"
}

/// The copy itself, behind `SecretStorage` (the Keychain in the app, memory in tests).
public struct ConfigBackupStore: Sendable {
    /// The Keychain service of the backup items. The app makes them readable after the first
    /// unlock, on this device only, never synchronized.
    public static let keychainService = "com.grlbrwrg.moshammer.config-backup"
    static let configAccount = "config.v1"
    static let metadataAccount = "config-meta.v1"
    static let knownHostsAccount = "known-hosts.v1"

    public struct Backup: Equatable, Sendable {
        public var text: String
        public var metadata: ConfigBackupMetadata
        /// `FileKnownHostsStore.backupData()` of that time, if it was stored.
        public var knownHosts: Data?
    }

    private let storage: any SecretStorage

    public init(storage: any SecretStorage) {
        self.storage = storage
    }

    public func metadata() async -> ConfigBackupMetadata? {
        guard let data = try? await storage.data(for: Self.metadataAccount) else { return nil }
        return try? Self.decoder.decode(ConfigBackupMetadata.self, from: data)
    }

    /// The stored copy; `nil` when there is none or its parts do not fit together.
    public func load() async -> Backup? {
        guard let metadata = await metadata(),
            let data = try? await storage.data(for: Self.configAccount),
            let text = String(data: data, encoding: .utf8)
        else { return nil }
        let knownHosts = try? await storage.data(for: Self.knownHostsAccount)
        return Backup(text: text, metadata: metadata, knownHosts: knownHosts)
    }

    public enum StoreResult: Equatable, Sendable {
        case unchanged(ConfigBackupMetadata)
        case stored(ConfigBackupMetadata)
        case tooLarge(bytes: Int)
    }

    /// Stores `text` (a valid config) with its metadata, unless the copy already has it.
    /// `knownHosts`, when given, is stored beside it either way.
    @discardableResult
    public func store(
        text: String, configuration: Configuration, appVersion: String, knownHosts: (data: Data, count: Int)? = nil,
        now: Date = Date()
    ) async throws -> StoreResult {
        let existing = await metadata()
        switch ConfigBackupPlanner.storeDecision(text: text, existing: existing) {
        case .tooLarge(let bytes):
            return .tooLarge(bytes: bytes)
        case .unchanged:
            guard var existing else { return .tooLarge(bytes: 0) }
            if let knownHosts, knownHosts.data.count <= ConfigBackupPlanner.maxBytes {
                let stored = try? await storage.data(for: Self.knownHostsAccount)
                if existing.knownHostCount != knownHosts.count || stored != knownHosts.data {
                    try await storage.setData(knownHosts.data, for: Self.knownHostsAccount)
                    existing.knownHostCount = knownHosts.count
                    try await storage.setData(try Self.encoder.encode(existing), for: Self.metadataAccount)
                }
            }
            return .unchanged(existing)
        case .store:
            var metadata = ConfigBackupMetadata(
                text: text, configuration: configuration, appVersion: appVersion, savedAt: now,
                knownHostCount: existing?.knownHostCount)
            if let knownHosts, knownHosts.data.count <= ConfigBackupPlanner.maxBytes {
                try await storage.setData(knownHosts.data, for: Self.knownHostsAccount)
                metadata.knownHostCount = knownHosts.count
            }
            // The text first: metadata without its text would offer a restore of nothing.
            try await storage.setData(Data(text.utf8), for: Self.configAccount)
            try await storage.setData(try Self.encoder.encode(metadata), for: Self.metadataAccount)
            return .stored(metadata)
        }
    }

    public func delete() async throws {
        try await storage.deleteData(for: Self.metadataAccount)
        try await storage.deleteData(for: Self.configAccount)
        try await storage.deleteData(for: Self.knownHostsAccount)
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
