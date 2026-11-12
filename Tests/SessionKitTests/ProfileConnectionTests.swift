import Foundation
import KeyStore
import MoshammerConfig
import Testing
import Transport

@testable import SessionKit

@Suite struct ProfileConnectionTests {
    private func profiles(_ toml: String) throws -> [Profile] {
        let text = ConfigCodec.encode(Presets.defaultConfiguration) + "\n" + toml
        return try ConfigCodec.decode(text).configuration.profiles
    }

    @Test func planFromTOMLWithDefaults() throws {
        let profile = try #require(
            try profiles(
                """
                [[profiles]]
                id = "devbox"
                host = " dev.example.com "
                user = "alice"
                """
            ).first)
        let plan = ProfileConnectionPlan(profile: profile)
        #expect(plan.profileID == "devbox")
        #expect(plan.host == "dev.example.com")
        #expect(plan.port == 22)
        #expect(plan.user == "alice")
        #expect(plan.transport == .ssh)
        #expect(plan.authentication == .password)
        // The default startup command attaches (or creates) a Zellij session named after the id.
        #expect(plan.startupCommand == SSHStartupCommand("zellij attach -c devbox"))
        #expect(plan.endpoint == "alice@dev.example.com:22")

        let terminal = plan.terminalConfig(cols: 100, rows: 30)
        #expect(terminal.term == "xterm-256color")
        #expect(terminal.cols == 100)
        #expect(terminal.rows == 30)
        #expect(terminal.startupCommand?.execString == "exec $SHELL -lc 'zellij attach -c devbox'")
        #expect(terminal.environment == [SSHEnvironmentVariable(name: "COLORTERM", value: "truecolor")])
    }

    @Test func emptyStartupCommandMeansLoginShell() throws {
        let all = try profiles(
            """
            [[profiles]]
            id = "plain"
            host = "h"
            user = "u"
            startup_command = ""

            [[profiles]]
            id = "blank"
            host = "h"
            user = "u"
            startup_command = "   "

            [[profiles]]
            id = "custom"
            host = "h"
            port = 2222
            user = "u"
            transport = "mosh"
            ssh_key = "abc-123"
            startup_command = "tmux new -A -s main"
            """)
        #expect(ProfileConnectionPlan(profile: all[0]).startupCommand == nil)
        #expect(ProfileConnectionPlan(profile: all[1]).startupCommand == nil)
        #expect(ProfileConnectionPlan(profile: all[0]).terminalConfig(cols: 80, rows: 24).startupCommand == nil)

        let custom = ProfileConnectionPlan(profile: all[2])
        #expect(custom.startupCommand == SSHStartupCommand("tmux new -A -s main"))
        #expect(custom.port == 2222)
        #expect(custom.transport == .mosh)
        #expect(custom.authentication == .key(SSHKeyID(rawValue: "abc-123")))
    }

    private func kinds(_ methods: [SSHAuthMethod]) -> [String] {
        methods.map {
            switch $0 {
            case .publicKey(let authenticator): "key:\(authenticator.publicKey.keyType)"
            case .password: "password"
            }
        }
    }

    @Test func keyProfileOffersTheKeyThenThePasswordFallback() async throws {
        let store = InMemoryKeyStore()
        let key = try await store.generate(type: .ed25519, name: "k")
        let plan = ProfileConnectionPlan(
            profile: Profile(id: "p", name: "P", host: "h", port: 2200, user: "u", sshKey: key.id.rawValue))
        #expect(plan.authentication == .key(key.id))

        let config = try await ProfileConnector.connectionConfig(
            for: plan, keyStore: store, password: SSHPasswordProvider { nil })
        #expect(config.host == "h")
        #expect(config.port == 2200)
        #expect(config.user == "u")
        #expect(kinds(config.authMethods) == ["key:ssh-ed25519", "password"])
        guard case .publicKey(let authenticator) = config.authMethods[0] else { return }
        #expect(authenticator.publicKey.blob == key.publicKeyBlob)

        // Without a password provider there is no fallback.
        let keyOnly = try await ProfileConnector.authMethods(for: plan, keyStore: store, password: nil)
        #expect(kinds(keyOnly) == ["key:ssh-ed25519"])
    }

    @Test func softwareP256KeyStandsInForTheEnclave() async throws {
        let store = InMemoryKeyStore()
        let key = try await store.generate(type: .ecdsaP256, name: "k")
        let plan = ProfileConnectionPlan(profile: Profile(id: "p", name: "P", host: "h", user: "u", sshKey: key.id.rawValue))
        let methods = try await ProfileConnector.authMethods(for: plan, keyStore: store, password: nil)
        #expect(kinds(methods) == ["key:ecdsa-sha2-nistp256"])
    }

    @Test func passwordProfileUsesOnlyThePassword() async throws {
        let plan = ProfileConnectionPlan(profile: Profile(id: "p", name: "P", host: "h", user: "u"))
        let methods = try await ProfileConnector.authMethods(
            for: plan, keyStore: InMemoryKeyStore(), password: .fixed("secret"))
        #expect(kinds(methods) == ["password"])
        // An empty `ssh_key` is treated like a missing one.
        let empty = ProfileConnectionPlan(profile: Profile(id: "p", name: "P", host: "h", user: "u", sshKey: ""))
        #expect(empty.authentication == .password)
    }

    @Test func missingKeyIsAClearError() async {
        let plan = ProfileConnectionPlan(profile: Profile(id: "p", name: "P", host: "h", user: "u", sshKey: "gone"))
        await #expect(throws: ProfileConnectionError.keyNotFound("gone")) {
            _ = try await ProfileConnector.authMethods(for: plan, keyStore: InMemoryKeyStore(), password: nil)
        }
        #expect(!ProfileConnectionError.keyNotFound("gone").userMessage.contains("gone"))
    }

    @Test func enclaveKeyWithoutABackendIsUnusable() async throws {
        // A key index restored onto a device without the enclave backend.
        let storage = InMemorySecretStorage()
        let withEnclave = StorageBackedKeyStore(storage: storage, secureEnclave: SoftwareEnclave())
        let key = try await withEnclave.generate(type: .ecdsaP256SecureEnclave, name: "se")
        let plan = ProfileConnectionPlan(profile: Profile(id: "p", name: "P", host: "h", user: "u", sshKey: key.id.rawValue))

        let methods = try await ProfileConnector.authMethods(for: plan, keyStore: withEnclave, password: nil)
        #expect(kinds(methods) == ["key:ecdsa-sha2-nistp256"])

        let without = StorageBackedKeyStore(storage: storage)
        await #expect(throws: ProfileConnectionError.keyUnusable(key.id.rawValue)) {
            _ = try await ProfileConnector.authMethods(for: plan, keyStore: without, password: nil)
        }
    }
}
