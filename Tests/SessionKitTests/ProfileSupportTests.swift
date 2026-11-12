import Foundation
import Synchronization
import KeyStore
import MoshammerConfig
import Testing
import Transport

@testable import SessionKit

@Suite struct ProfileNamingTests {
    @Test func slugs() {
        #expect(ProfileNaming.slug("Dev box") == "dev-box")
        #expect(ProfileNaming.slug("192.0.2.10") == "192-0-2-10")
        #expect(ProfileNaming.slug("dev.example.com") == "dev-example-com")
        #expect(ProfileNaming.slug("  --Ünï_code!! ") == "n-_code")
        #expect(ProfileNaming.slug("日本") == "host")
        #expect(ProfileNaming.slug("", fallback: "profile") == "profile")
    }

    @Test func uniqueIDs() {
        #expect(ProfileNaming.uniqueID("a", existing: []) == "a")
        #expect(ProfileNaming.uniqueID("a", existing: ["a"]) == "a-2")
        #expect(ProfileNaming.uniqueID("a", existing: ["a", "a-2", "a-3"]) == "a-4")
    }

    @Test func duplicateGetsANewIDAndFollowsTheDefaultStartupCommand() {
        var config = Presets.defaultConfiguration
        let original = Profile(id: "devbox", name: "Dev box", host: "h", user: "u", sshKey: "k")
        config.profiles = [original]
        let copy = ProfileNaming.duplicate(original, in: config)
        #expect(copy.id == "devbox-copy")
        #expect(copy.name == "Dev box copy")
        #expect(copy.startupCommand == "zellij attach -c devbox-copy")
        #expect(copy.sshKey == "k")
        config.profiles.append(copy)
        #expect(ProfileNaming.duplicate(original, in: config).id == "devbox-copy-2")
        #expect(config.validate().isEmpty)

        var custom = original
        custom.startupCommand = "tmux a"
        #expect(ProfileNaming.duplicate(custom, in: config).startupCommand == "tmux a")
    }
}

@Suite struct SpikeMigrationTests {
    private func defaults(_ values: [String: String]) -> (String) -> String? {
        { values[$0] }
    }

    @Test func nothingToMigrateWithoutHostOrUser() {
        #expect(SpikeSettings(read: defaults([:])) == nil)
        #expect(SpikeSettings(read: defaults(["spike.connect.host": "h"])) == nil)
        #expect(SpikeSettings(read: defaults(["spike.connect.host": "  ", "spike.connect.user": "u"])) == nil)
        #expect(SpikeMigration.initialConfiguration(spike: nil, appKeyID: SSHKeyID()) == nil)
    }

    @Test func keyModeHostBecomesTheFirstProfile() throws {
        let spike = try #require(
            SpikeSettings(
                read: defaults([
                    "spike.connect.host": " 192.0.2.10 ", "spike.connect.port": "22",
                    "spike.connect.user": "alice", "spike.connect.startupCommand": "zellij attach -c main",
                    "spike.connect.authMode": "key", "spike.connect.dockerHost": "192.0.2.10",
                ])))
        let keyID = SSHKeyID()
        let config = try #require(SpikeMigration.initialConfiguration(spike: spike, appKeyID: keyID))
        #expect(config.profiles.count == 1)
        let profile = config.profiles[0]
        #expect(profile.id == "192-0-2-10")
        #expect(profile.name == "192.0.2.10")
        #expect(profile.host == "192.0.2.10")
        #expect(profile.port == 22)
        #expect(profile.user == "alice")
        #expect(profile.sshKey == keyID.rawValue)
        #expect(profile.startupCommand == "zellij attach -c main")
        #expect(profile.transport == .ssh)
        // The rest is the default configuration, and the result is a valid, saveable config.
        #expect(config.keyBars == Presets.defaultConfiguration.keyBars)
        #expect(config.validate(knownKeyIDs: [keyID.rawValue]).isEmpty)
        let store = ConfigStore(storage: InMemoryConfigStorage())
        #expect(try store.save(config) == .written(backedUp: false))
        #expect(try store.load().config.configuration == config)
    }

    @Test func passwordModeAndOddValues() {
        let spike = SpikeSettings(host: "docker.lan", port: "abc", user: "tester", startupCommand: "  ", authMode: "password")
        let profile = SpikeMigration.profile(from: spike, appKeyID: SSHKeyID(), existingIDs: ["docker-lan"])
        #expect(profile.id == "docker-lan-2")
        #expect(profile.port == 22)
        #expect(profile.sshKey == nil)
        // The spike's empty field meant a plain shell; it must not turn into the Zellij default.
        #expect(profile.startupCommand == "")
        #expect(ProfileConnectionPlan(profile: profile).startupCommand == nil)

        // Key mode, but the app key is unavailable: password auth.
        let noKey = SpikeMigration.profile(from: SpikeSettings(host: "h", port: "70000", user: "u"), appKeyID: nil)
        #expect(noKey.sshKey == nil)
        #expect(noKey.port == 22)
    }

    @Test func theSpikeKeysAndNamesStayAsTheInstalledAppWroteThem() {
        // These identify data written by the build on the maintainer's phone; changing them orphans it.
        #expect(SpikeSettings.keyPrefix == "spike.connect.")
        #expect(SpikeSettings.appKeyName == "moshammer-iphone")
    }
}

@Suite struct ProfilePasswordStoreTests {
    @Test func accountsAreNamespacedPerProfile() {
        #expect(ProfilePasswordStore.account(forProfileID: "devbox") == "profile-password.devbox")
        #expect(ProfilePasswordStore.keychainService == "com.grlbrwrg.moshammer.passwords")
    }

    @Test func saveReadDelete() async throws {
        let storage = InMemorySecretStorage()
        let store = ProfilePasswordStore(storage: storage)
        #expect(try await store.password(forProfileID: "a") == nil)
        #expect(await !store.hasPassword(forProfileID: "a"))

        try await store.save("pässword 1", forProfileID: "a")
        try await store.save("two", forProfileID: "b")
        #expect(try await store.password(forProfileID: "a") == "pässword 1")
        #expect(try await store.password(forProfileID: "b") == "two")
        #expect(await store.hasPassword(forProfileID: "a"))
        #expect(await storage.accounts == ["profile-password.a", "profile-password.b"])

        try await store.save("changed", forProfileID: "a")
        #expect(try await store.password(forProfileID: "a") == "changed")

        try await store.delete(forProfileID: "a")
        try await store.delete(forProfileID: "a")  // not an error
        #expect(try await store.password(forProfileID: "a") == nil)
        #expect(try await store.password(forProfileID: "b") == "two")
    }

    @Test func doesNotCollideWithTheKeyStoreEvenInSharedStorage() async throws {
        let storage = InMemorySecretStorage()
        let keys = StorageBackedKeyStore(storage: storage)
        let passwords = ProfilePasswordStore(storage: storage)
        let key = try await keys.generate(type: .ed25519, name: "k")
        // Profile ids that look like key store accounts.
        try await passwords.save("x", forProfileID: "index.v1")
        try await passwords.save("y", forProfileID: "key.\(key.id.rawValue)")
        #expect(try await keys.list() == [key])
        _ = try await keys.signer(for: key.id)
        try await passwords.delete(forProfileID: "index.v1")
        #expect(try await keys.list() == [key])
    }
}

@Suite struct KeyStoreLayoutTests {
    /// The spike's key lives in the Keychain under these account names (service
    /// `com.grlbrwrg.moshammer.keys`). M2 must keep reading the same items.
    @Test func storageAccountsAreUnchanged() async throws {
        let storage = InMemorySecretStorage()
        let store = StorageBackedKeyStore(storage: storage)
        let key = try await store.generate(type: .ed25519, name: SpikeSettings.appKeyName)
        #expect(await storage.accounts == ["index.v1", "key.\(key.id.rawValue)"])

        // A second store over the same storage (the M2 app) lists and uses the spike's key.
        let reopened = StorageBackedKeyStore(storage: storage, secureEnclave: SoftwareEnclave())
        #expect(try await reopened.list() == [key])
        let signature = try await reopened.sign(Data("challenge".utf8), with: key.id)
        #expect(key.publicKey.isValidSignature(signature, for: Data("challenge".utf8)))
    }
}

@Suite struct KnownHostsListingTests {
    private let key1 = SSHHostKey(keyType: "ssh-ed25519", blob: Data([1, 2, 3, 4]))
    private let key2 = SSHHostKey(keyType: "ecdsa-sha2-nistp256", blob: Data([9, 8, 7]))

    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "moshammer-known-hosts-\(UUID().uuidString)")
            .appending(path: "known_hosts.json")
    }

    @Test func listsHostsWithFirstSeenDates() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let clock = ManualDate()
        let store = FileKnownHostsStore(fileURL: url, now: { clock.now })
        #expect(try await store.allHosts().isEmpty)

        try await store.add(key1, host: "Example.org", port: 22)
        clock.advance(100)
        try await store.add(key2, host: "example.org", port: 22)  // same host: date stays
        try await store.add(key2, host: "10.0.0.5", port: 2222)

        let expected = [
            KnownHost(host: "example.org", port: 22, keys: [key1, key2], firstSeen: Date(timeIntervalSince1970: 1_000_000)),
            KnownHost(host: "10.0.0.5", port: 2222, keys: [key2], firstSeen: Date(timeIntervalSince1970: 1_000_100)),
        ]
        #expect(try await store.allHosts() == expected)
        #expect(try await FileKnownHostsStore(fileURL: url).allHosts() == expected)
        #expect(expected.map(\.id) == ["example.org:22", "10.0.0.5:2222"])

        try await store.removeAll(host: "EXAMPLE.org", port: 22)
        #expect(try await store.allHosts().map(\.host) == ["10.0.0.5"])
    }

    @Test func readsFilesWrittenBeforeDatesWereRecorded() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // The M1 spike's format: no firstSeen.
        let old = #"{"hosts":[{"host":"old.example","keys":[{"blob":"AQIDBA==","keyType":"ssh-ed25519"}],"port":22}],"version":1}"#
        try Data(old.utf8).write(to: url)

        let store = FileKnownHostsStore(fileURL: url)
        #expect(try await store.allHosts() == [KnownHost(host: "old.example", port: 22, keys: [key1], firstSeen: nil)])
        #expect(try await store.knownKeys(host: "old.example", port: 22) == [key1])
        // Adding another host keeps the old entry readable.
        try await store.add(key2, host: "new.example", port: 22)
        let reopened = try await FileKnownHostsStore(fileURL: url).allHosts()
        #expect(reopened.map(\.host) == ["old.example", "new.example"])
        #expect(reopened[0].firstSeen == nil)
        #expect(reopened[1].firstSeen != nil)
    }
}

/// A settable wall clock.
final class ManualDate: Sendable {
    private let seconds = Mutex<Double>(1_000_000)
    var now: Date { Date(timeIntervalSince1970: seconds.withLock { $0 }) }
    func advance(_ by: Double) { seconds.withLock { $0 += by } }
}

/// A software P-256 key behind the Secure Enclave interface: the "handle" is the scalar.
struct SoftwareEnclave: SecureEnclaveP256Backend {
    func generateKey() async throws -> SecureEnclaveKeyHandle {
        let key = SSHPrivateKey.generateP256()
        // The uncompressed point is the last string of the public key blob.
        return SecureEnclaveKeyHandle(handle: key.rawPrivateKey, publicKeyX963: Data(key.publicKey.blob.suffix(65)))
    }

    func sign(_ data: Data, handle: SecretBytes) async throws -> ECDSASignatureBytes {
        let key = try SSHPrivateKey(p256Scalar: handle)
        let blob = try key.sshSignature(for: data)
        return .raw(try SignerAuthenticator.rawSignature(fromBlob: blob, algorithm: .ecdsaP256))
    }
}
