import Testing
@testable import MoshammerConfig

/// `app.lock_enabled`: an additive, optional field of schema v1.
@Suite struct AppLockSettingTests {
    @Test func defaultsToEnabledWhenTheKeyIsMissing() throws {
        let loaded = try load("schema_version = 1\n[app]\nlock_timeout_seconds = 30\n")
        #expect(loaded.configuration.app.lockEnabled)
        #expect(loaded.configuration.app.lockTimeoutSeconds == 30)
        #expect(loaded.warnings.isEmpty)
    }

    @Test func readsAndWritesFalse() throws {
        let loaded = try load("schema_version = 1\n[app]\nlock_enabled = false\n")
        #expect(!loaded.configuration.app.lockEnabled)
        let saved = ConfigCodec.encode(loaded.configuration)
        #expect(saved.contains("lock_enabled = false"))
        #expect(try load(saved).configuration == loaded.configuration)
    }

    @Test func wrongTypeIsAnError() {
        let found = issues("schema_version = 1\n[app]\nlock_enabled = \"no\"\n")
        #expect(errorPaths(found) == ["app.lock_enabled"])
    }
}
