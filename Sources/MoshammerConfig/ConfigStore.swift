#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import Synchronization

/// Where config files live. Small on purpose so tests can use `InMemoryConfigStorage`.
public protocol ConfigStorage: Sendable {
    /// The file's text, or `nil` if it does not exist.
    func read(_ name: String) throws -> String?
    /// Replaces the file atomically.
    func write(_ name: String, contents: String) throws
}

/// Files in one directory.
public struct FileConfigStorage: ConfigStorage {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func read(_ name: String) throws -> String? {
        let url = directory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        return String(decoding: data, as: UTF8.self)
    }

    public func write(_ name: String, contents: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: directory.appendingPathComponent(name), options: .atomic)
    }
}

/// Files in memory, for tests and previews.
public final class InMemoryConfigStorage: ConfigStorage {
    private let files: Mutex<[String: String]>

    public init(_ files: [String: String] = [:]) {
        self.files = Mutex(files)
    }

    public func read(_ name: String) throws -> String? {
        files.withLock { $0[name] }
    }

    public func write(_ name: String, contents: String) throws {
        files.withLock { $0[name] = contents }
    }

    public var snapshot: [String: String] { files.withLock { $0 } }
}

/// Loads and saves `config.toml`, keeping the previous file as `config.toml.bak`.
public struct ConfigStore: Sendable {
    public let storage: any ConfigStorage
    public let fileName: String
    public var backupFileName: String { fileName + ".bak" }
    public var migrations: MigrationRegistry

    public init(storage: any ConfigStorage, fileName: String = "config.toml", migrations: MigrationRegistry = .standard) {
        self.storage = storage
        self.fileName = fileName
        self.migrations = migrations
    }

    /// Loads the config. If there is no file yet, returns `Presets.defaultConfiguration` and writes
    /// nothing; `isNew` tells the caller.
    public func load(knownKeyIDs: Set<String>? = nil) throws(ConfigError) -> (config: LoadedConfig, isNew: Bool) {
        let text: String?
        do { text = try storage.read(fileName) } catch { throw .storage("\(error)") }
        guard let text else {
            let defaults = LoadedConfig(configuration: Presets.defaultConfiguration, warnings: [], migratedFrom: [],
                                        hasComments: false)
            return (defaults, true)
        }
        return (try ConfigCodec.decode(text, knownKeyIDs: knownKeyIDs, migrations: migrations), false)
    }

    public enum SaveResult: Sendable, Equatable {
        /// The file already had this content; nothing was written.
        case unchanged
        /// Written; the previous content (if any) is in the backup file.
        case written(backedUp: Bool)
    }

    /// Validates, then writes canonical TOML. The previous file is copied to `backupFileName` first.
    ///
    /// Refuses to save (and changes nothing) when the configuration has errors, or when the file on
    /// disk has a newer schema version than this build supports.
    @discardableResult
    public func save(_ configuration: Configuration, knownKeyIDs: Set<String>? = nil) throws(ConfigError) -> SaveResult {
        let issues = ConfigCodec.dedupe(configuration.validate(knownKeyIDs: knownKeyIDs))
        if issues.contains(where: { $0.severity == .error }) { throw .invalid(issues) }

        let new = ConfigCodec.encode(configuration)
        let old: String?
        do { old = try storage.read(fileName) } catch { throw .storage("\(error)") }
        if let old {
            if old == new { return .unchanged }
            if let v = ConfigCodec.schemaVersion(of: old), v > migrations.currentVersion {
                throw .unsupportedSchemaVersion(found: v, supported: migrations.currentVersion)
            }
        }
        do {
            if let old { try storage.write(backupFileName, contents: old) }
            try storage.write(fileName, contents: new)
        } catch {
            throw .storage("\(error)")
        }
        return .written(backedUp: old != nil)
    }
}
