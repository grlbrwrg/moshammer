import Foundation
import Testing
@testable import MoshammerConfig

/// A pretend schema v0: `[[hosts]]` with `hostname` and `mosh = true|false`.
let fakeV0toV1 = Migration(from: 0, summary: "rename hosts → profiles") { doc in
    guard let hosts = doc.removeValue(forKey: "hosts")?.arrayValue else { return }
    doc["profiles"] = .array(hosts.map { host in
        var t = host.tableValue ?? [:]
        t["host"] = t.removeValue(forKey: "hostname")
        if case .boolean(let mosh)? = t.removeValue(forKey: "mosh") { t["transport"] = .string(mosh ? "mosh" : "ssh") }
        return .table(t)
    })
}

@Suite struct MigrationTests {
    static let v0 = """
    schema_version = 0

    [[hosts]]
    id = "devbox"
    hostname = "dev.example.com"
    user = "alice"
    mosh = true
    keep_me = "unknown keys pass through migrations"

    [[themes]]
    id = "dracula"
    foreground = "#ffffff"
    background = "#000000"
    palette = ["#000000", "#000000", "#000000", "#000000", "#000000", "#000000", "#000000", "#000000",
               "#000000", "#000000", "#000000", "#000000", "#000000", "#000000", "#000000", "#000000"]

    [[keybars]]
    id = "claude-zellij"

    [[gesture_maps]]
    id = "default"
    """

    @Test func fakeV0MigratesToV1() throws {
        let registry = MigrationRegistry(currentVersion: 1, steps: [fakeV0toV1])
        let loaded = try ConfigCodec.decode(Self.v0, migrations: registry)
        #expect(loaded.migratedFrom == [0])
        let p = try #require(loaded.configuration.profiles.first)
        #expect(p.host == "dev.example.com")
        #expect(p.transport == .mosh)
        #expect(p.extra["keep_me"] == .string("unknown keys pass through migrations"))
        #expect(ConfigCodec.encode(loaded.configuration).hasPrefix("schema_version = 1\n"))
    }

    @Test func stepsRunInOrder() throws {
        let minusOne = Migration(from: -1, summary: "rename host_list → hosts") { doc in
            doc["hosts"] = doc.removeValue(forKey: "host_list")
        }
        let text = Self.v0.replacingOccurrences(of: "schema_version = 0", with: "schema_version = -1")
            .replacingOccurrences(of: "[[hosts]]", with: "[[host_list]]")
        // Registered out of order on purpose.
        let registry = MigrationRegistry(currentVersion: 1, steps: [fakeV0toV1, minusOne])
        let loaded = try ConfigCodec.decode(text, migrations: registry)
        #expect(loaded.migratedFrom == [-1, 0])
        #expect(loaded.configuration.profiles.map(\.host) == ["dev.example.com"])
    }

    @Test func missingStepFails() {
        #expect(throws: ConfigError.migrationFailed(from: 0, message: "no migration from schema version 0 to 1")) {
            try ConfigCodec.decode(Self.v0)
        }
    }

    @Test func failingStepReportsAndChangesNothing() {
        struct Boom: Error, CustomStringConvertible { var description: String { "boom" } }
        let registry = MigrationRegistry(currentVersion: 1, steps: [Migration(from: 0, summary: "explode") { _ in throw Boom() }])
        #expect(throws: ConfigError.migrationFailed(from: 0, message: "explode: boom")) {
            try ConfigCodec.decode(Self.v0, migrations: registry)
        }
    }

    @Test func newerSchemaIsRefused() {
        let text = "schema_version = 2\nfuture = { x = 1 }\n"
        #expect(throws: ConfigError.unsupportedSchemaVersion(found: 2, supported: 1)) {
            try ConfigCodec.decode(text)
        }
        #expect(ConfigError.unsupportedSchemaVersion(found: 2, supported: 1).description ==
            "The config file uses schema version 2, but this version of Moshammer supports up to 1. Update the app; the file was not changed.")
    }
}

@Suite struct StoreTests {
    @Test func missingFileGivesDefaultsAndWritesNothing() throws {
        let storage = InMemoryConfigStorage()
        let (loaded, isNew) = try ConfigStore(storage: storage).load()
        #expect(isNew)
        #expect(loaded.configuration == Presets.defaultConfiguration)
        #expect(storage.snapshot.isEmpty)
    }

    @Test func saveWritesBackupOfPreviousFile() throws {
        let original = "# my notes\n" + defaultTOML()
        let storage = InMemoryConfigStorage(["config.toml": original])
        let store = ConfigStore(storage: storage)
        let (loaded, _) = try store.load()
        #expect(loaded.hasComments)

        var c = loaded.configuration
        c.app.lockTimeoutSeconds = 5
        #expect(try store.save(c) == .written(backedUp: true))
        #expect(storage.snapshot["config.toml.bak"] == original)
        #expect(storage.snapshot["config.toml"] == ConfigCodec.encode(c))

        #expect(try store.save(c) == .unchanged)
        #expect(storage.snapshot["config.toml.bak"] == original)
    }

    @Test func firstSaveHasNoBackup() throws {
        let storage = InMemoryConfigStorage()
        #expect(try ConfigStore(storage: storage).save(Presets.defaultConfiguration) == .written(backedUp: false))
        #expect(storage.snapshot.keys.sorted() == ["config.toml"])
    }

    @Test func saveRefusesInvalidConfig() {
        let storage = InMemoryConfigStorage(["config.toml": defaultTOML()])
        var c = Presets.defaultConfiguration
        c.themes[0].foreground = "red"
        #expect(throws: ConfigError.self) { try ConfigStore(storage: storage).save(c) }
        #expect(storage.snapshot["config.toml"] == defaultTOML())
        #expect(storage.snapshot["config.toml.bak"] == nil)
    }

    @Test func saveNeverOverwritesNewerSchema() {
        let newer = "schema_version = 7\n[stuff]\na = 1\n"
        let storage = InMemoryConfigStorage(["config.toml": newer])
        let store = ConfigStore(storage: storage)
        #expect(throws: ConfigError.unsupportedSchemaVersion(found: 7, supported: 1)) { try store.load() }
        #expect(throws: ConfigError.unsupportedSchemaVersion(found: 7, supported: 1)) {
            try store.save(Presets.defaultConfiguration)
        }
        #expect(storage.snapshot == ["config.toml": newer])
    }

    @Test func fileStorageRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("moshammer-config-test-\(UInt32.random(in: 0...UInt32.max))")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ConfigStore(storage: FileConfigStorage(directory: dir))
        try store.save(Presets.defaultConfiguration)
        var c = try store.load().config.configuration
        c.app.linkOpenMode = .copy
        try store.save(c)
        #expect(try store.load().config.configuration == c)
        #expect(try FileConfigStorage(directory: dir).read("config.toml.bak") == ConfigCodec.encode(Presets.defaultConfiguration))
    }
}
