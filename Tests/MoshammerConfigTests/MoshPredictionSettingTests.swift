import Testing
@testable import MoshammerConfig

/// `prediction` in a host's `[profiles.mosh]`: local echo over Mosh (MoshKit ADR 0020).
@Suite struct MoshPredictionSettingTests {
    static func profile(_ id: String, _ extra: String = "") -> String {
        """

        [[profiles]]
        id = "\(id)"
        name = "\(id)"
        host = "h"
        user = "u"
        transport = "mosh"
        \(extra)

        """
    }

    @Test func theDefaultIsAdaptiveAndIsNotWritten() throws {
        #expect(Profile(id: "a", name: "A", host: "h", user: "u").moshPrediction == .adaptive)
        let text = defaultTOML() + Self.profile("a")
        let loaded = try ConfigCodec.decode(text)
        #expect(loaded.warnings.isEmpty)
        #expect(loaded.configuration.profile(id: "a")?.moshPrediction == .adaptive)
        // A file from before the setting existed is saved as it was.
        #expect(!ConfigCodec.encode(loaded.configuration).contains("prediction ="))
    }

    @Test func everyValueRoundTrips() throws {
        let text = defaultTOML()
            + Self.profile("always", "[profiles.mosh]\nprediction = \"always\"")
            + Self.profile("never", "[profiles.mosh]\nprediction = \"never\"")
            + Self.profile("adaptive", "[profiles.mosh]\nprediction = \"adaptive\"")
        let configuration = try ConfigCodec.decode(text).configuration
        #expect(configuration.profile(id: "always")?.moshPrediction == .always)
        #expect(configuration.profile(id: "never")?.moshPrediction == .never)
        #expect(configuration.profile(id: "adaptive")?.moshPrediction == .adaptive)
        let saved = ConfigCodec.encode(configuration)
        #expect(saved.contains("\nprediction = \"always\""))
        #expect(saved.contains("\nprediction = \"never\""))
        // Written only when it is not the default.
        #expect(saved.components(separatedBy: "\nprediction = ").count == 3)
        #expect(try ConfigCodec.decode(saved).configuration == configuration)
        #expect(MoshPredictionMode.allowedValues == ["adaptive", "always", "never"])
    }

    @Test func anUnknownValueIsAnError() {
        let found = issues(defaultTOML() + Self.profile("a", "[profiles.mosh]\nprediction = \"sometimes\""))
        #expect(found == [
            ConfigIssue(.error, path: "profiles[0].mosh.prediction", "unknown value \"sometimes\"; allowed: adaptive, always, never"),
        ])
    }

    @Test func aChangeIsListedInTheSummaryAndIsNotSensitive() {
        var old = Presets.defaultConfiguration
        old.profiles = [Profile(id: "devbox", name: "Dev box", host: "dev.example.com", user: "alice", transport: .mosh)]
        var new = old
        new.profiles[0].moshPrediction = .never
        let summary = old.changes(to: new)
        #expect(summary.groups.first { $0.title == "Hosts" }?.lines.map(\.text) == ["Dev box (devbox): mosh.prediction adaptive → never"])
        #expect(summary.sensitiveCount == 0)
    }

    /// The example in the instructions for a coding agent on the host.
    @Test func theAgentInstructionsExampleLoads() throws {
        #expect(ConfigAgentInstructions.guide.contains("prediction = \"never\""))
        let text = ConfigCodec.encode(Presets.defaultConfiguration) + "\n" + ConfigAgentInstructions.hostExample
            + "\n[profiles.mosh]\nprediction = \"never\"\n"
        let loaded = try ConfigCodec.decode(text)
        #expect(loaded.warnings.isEmpty)
        #expect(loaded.configuration.profiles.first?.moshPrediction == .never)
    }

    @Test func theSchemaReferenceNamesIt() {
        let field = ConfigSchema.tables.first { $0.path == ["profiles", "mosh"] }?.fields.first { $0.name == "prediction" }
        #expect(field?.allowed == ["adaptive", "always", "never"])
        #expect(ConfigAgentInstructions.guide.contains("prediction: string (adaptive | always | never), default \"adaptive\""))
    }
}
