import Foundation
import KeyStore
import MoshammerConfig
import Testing
import Transport

@testable import SessionKit

/// The Keychain copy of config.toml (ADR 0017): what is stored when, and the restore decisions.
struct ConfigBackupTests {
    private let text = ConfigCodec.encode(Presets.defaultConfiguration)
    private let date = Date(timeIntervalSince1970: 1_800_000_000)

    private func store() -> (ConfigBackupStore, InMemorySecretStorage) {
        let storage = InMemorySecretStorage()
        return (ConfigBackupStore(storage: storage), storage)
    }

    @Test func storesTextAndMetadataAndReadsThemBack() async throws {
        let (backup, storage) = store()
        #expect(await backup.metadata() == nil)
        #expect(await backup.load() == nil)
        var config = Presets.defaultConfiguration
        config.profiles = [Profile(id: "a", name: "A", host: "h", user: "u"), Profile(id: "b", name: "B", host: "h", user: "u")]
        let text = ConfigCodec.encode(config)
        let result = try await backup.store(text: text, configuration: config, appVersion: "1.0 (7)", now: date)
        let expected = ConfigBackupMetadata(
            savedAt: date, appVersion: "1.0 (7)", profileCount: 2, keyBarCount: 2, gestureMapCount: 2, themeCount: 3,
            sha256: ConfigDigest.sha256(text), byteCount: text.utf8.count)
        #expect(result == .stored(expected))
        #expect(await backup.metadata() == expected)
        #expect(await backup.load() == ConfigBackupStore.Backup(text: text, metadata: expected, knownHosts: nil))
        #expect(expected.contentsText == "2 hosts, 2 key bars, 3 themes")
        #expect(await storage.accounts == ["config-meta.v1", "config.v1"])
        #expect(ConfigBackupStore.keychainService == "com.grlbrwrg.moshammer.config-backup")
    }

    @Test func sameTextIsNotStoredAgainAndKeepsItsDate() async throws {
        let (backup, _) = store()
        try await backup.store(text: text, configuration: Presets.defaultConfiguration, appVersion: "1", now: date)
        let again = try await backup.store(
            text: text, configuration: Presets.defaultConfiguration, appVersion: "2", now: date.addingTimeInterval(99))
        guard case .unchanged(let metadata) = again else {
            Issue.record("expected unchanged")
            return
        }
        #expect(metadata.savedAt == date && metadata.appVersion == "1")
    }

    @Test func oversizedConfigIsSkipped() async throws {
        let (backup, storage) = store()
        let big = text + "# " + String(repeating: "x", count: ConfigBackupPlanner.maxBytes) + "\n"
        #expect(ConfigBackupPlanner.storeDecision(text: big, existing: nil) == .tooLarge(bytes: big.utf8.count))
        let result = try await backup.store(text: big, configuration: Presets.defaultConfiguration, appVersion: "1")
        #expect(result == .tooLarge(bytes: big.utf8.count))
        #expect(await storage.accounts.isEmpty)
        let limit = String(repeating: "x", count: ConfigBackupPlanner.maxBytes)
        #expect(ConfigBackupPlanner.storeDecision(text: limit, existing: nil) == .store)
    }

    @Test func knownHostsTravelAsASecondItem() async throws {
        let (backup, storage) = store()
        let hosts = Data("{\"hosts\":[],\"version\":1}".utf8)
        let stored = try await backup.store(
            text: text, configuration: Presets.defaultConfiguration, appVersion: "1", knownHosts: (hosts, 3), now: date)
        guard case .stored(let metadata) = stored else {
            Issue.record("expected stored")
            return
        }
        #expect(metadata.knownHostCount == 3)
        #expect(await backup.load()?.knownHosts == hosts)
        // A new host with an unchanged config updates the second item only.
        let more = Data("{\"hosts\":[1],\"version\":1}".utf8)
        let again = try await backup.store(
            text: text, configuration: Presets.defaultConfiguration, appVersion: "1", knownHosts: (more, 4))
        #expect(again == .unchanged({ var m = metadata; m.knownHostCount = 4; return m }()))
        #expect(await backup.load()?.knownHosts == more)
        try await backup.delete()
        #expect(await storage.accounts.isEmpty)
        #expect(await backup.load() == nil)
    }

    @Test func launchOffersARestoreOnlyWithoutAConfigFile() {
        let metadata = ConfigBackupMetadata(text: text, configuration: Presets.defaultConfiguration, appVersion: "1", savedAt: date)
        #expect(ConfigBackupPlanner.launchDecision(configFileExists: false, backup: metadata) == .offerRestore(metadata))
        #expect(ConfigBackupPlanner.launchDecision(configFileExists: true, backup: metadata) == .proceed)
        #expect(ConfigBackupPlanner.launchDecision(configFileExists: false, backup: nil) == .proceed)
    }

    @Test func startFreshHoldsTheBackupUntilTheFirstSave() {
        // Loads (also at the next launch) leave a held backup alone; a save replaces it.
        #expect(!ConfigBackupPlanner.mayStore(held: true, isSave: false))
        #expect(ConfigBackupPlanner.mayStore(held: true, isSave: true))
        #expect(ConfigBackupPlanner.mayStore(held: false, isSave: false))
        #expect(ConfigBackupPlanner.mayStore(held: false, isSave: true))
    }

    @Test func restoreCheckValidatesLikeAConfigFile() {
        guard case .valid(let loaded) = ConfigBackupPlanner.check(text) else {
            Issue.record("the default config must restore")
            return
        }
        #expect(loaded.configuration == Presets.defaultConfiguration)

        let newer = text.replacingOccurrences(of: "schema_version = 1", with: "schema_version = 99")
        guard case .invalid(let summary, let issues) = ConfigBackupPlanner.check(newer) else {
            Issue.record("a newer schema must not restore")
            return
        }
        #expect(summary.contains("schema version 99") && issues.isEmpty)

        let broken = text + "\n[[profiles]]\nid = \"x\"\n"
        guard case .invalid(_, let problems) = ConfigBackupPlanner.check(broken) else {
            Issue.record("a config with errors must not restore")
            return
        }
        #expect(problems.contains { $0.path == "profiles[0].host" })
        #expect(ConfigBackupPlanner.rescueFileName == "config.restored.toml")
    }

    @Test func knownHostsBackupOnlyAddsUnknownHosts() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "moshammer-kh-backup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let key1 = SSHHostKey(keyType: "ssh-ed25519", blob: Data([1, 2, 3]))
        let key2 = SSHHostKey(keyType: "ssh-ed25519", blob: Data([4, 5, 6]))

        let old = FileKnownHostsStore(fileURL: dir.appending(path: "old.json"))
        #expect(try await old.backupData() == nil)
        try await old.add(key1, host: "Dev.example.com", port: 22)
        try await old.add(key1, host: "pi", port: 2222)
        let backup = try #require(try await old.backupData())
        #expect(backup.count == 2)

        // A fresh installation that already trusted `pi` with another key keeps that key.
        let fresh = FileKnownHostsStore(fileURL: dir.appending(path: "new.json"))
        try await fresh.add(key2, host: "pi", port: 2222)
        #expect(try await fresh.restoreBackup(backup.data) == 1)
        #expect(try await fresh.knownKeys(host: "pi", port: 2222) == [key2])
        #expect(try await fresh.knownKeys(host: "dev.example.com", port: 22) == [key1])
        #expect(try await fresh.restoreBackup(backup.data) == 0)
        await #expect(throws: FileKnownHostsStore.StoreError.corrupted) { try await fresh.restoreBackup(Data("nope".utf8)) }
    }
}
