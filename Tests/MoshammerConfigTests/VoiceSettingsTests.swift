import Testing
@testable import MoshammerConfig

/// `[profiles.voice]`: the default "send at once", the one-time change of old files, and
/// the push-to-talk setting.
@Suite struct VoiceSettingsTests {
    static func profile(_ id: String, voice: String) -> String {
        """

        [[profiles]]
        id = "\(id)"
        name = "\(id)"
        host = "h"
        user = "u"
        \(voice.isEmpty ? "" : "\n[profiles.voice]\n\(voice)\n")
        """
    }

    /// A config file as an earlier build wrote it: no `voice_defaults_v2` in `[app]`.
    static func oldFile(_ profiles: String) -> String {
        defaultTOML().replacingOccurrences(of: "voice_defaults_v2 = true\n", with: "") + profiles
    }

    // MARK: Default

    @Test func newProfilesSendAtOnce() throws {
        #expect(VoiceSettings().mode == .autoSend)
        #expect(VoiceSettings().activation == .toggle)
        #expect(Profile(id: "a", name: "A", host: "h", user: "u").voice == VoiceSettings())
        // A profile without a voice table in a current file.
        let loaded = try ConfigCodec.decode(defaultTOML() + Self.profile("a", voice: ""))
        #expect(loaded.configuration.profile(id: "a")?.voice == VoiceSettings())
        #expect(loaded.voiceModeUpgraded.isEmpty)
    }

    @Test func reviewStaysAnOption() throws {
        // In a current file `review` is a choice and is kept.
        let loaded = try ConfigCodec.decode(defaultTOML() + Self.profile("a", voice: "mode = \"review\""))
        #expect(loaded.configuration.profile(id: "a")?.voice.mode == .review)
        #expect(loaded.voiceModeUpgraded.isEmpty)
        let saved = ConfigCodec.encode(loaded.configuration)
        #expect(saved.contains("mode = \"review\""))
        #expect(try ConfigCodec.decode(saved).configuration == loaded.configuration)
        #expect(VoiceMode.allowedValues == ["review", "auto_send", "auto_send_enter"])
    }

    // MARK: One-time upgrade

    @Test func freshConfigCarriesTheFlag() {
        #expect(Presets.defaultConfiguration.app.voiceDefaultsV2)
        #expect(AppSettings().voiceDefaultsV2)
        #expect(defaultTOML().contains("voice_defaults_v2 = true\n"))
    }

    @Test func oldFileGetsItsReviewProfilesChangedOnce() throws {
        let old = Self.oldFile(
            Self.profile("a", voice: "language = \"de\"\nmode = \"review\"")
                + Self.profile("b", voice: "mode = \"auto_send_enter\"")
                + Self.profile("c", voice: "mode = \"review\""))
        #expect(!old.contains("voice_defaults_v2"))
        let loaded = try ConfigCodec.decode(old)
        #expect(loaded.voiceModeUpgraded == ["a", "c"])
        #expect(loaded.warnings.isEmpty)
        #expect(loaded.migratedFrom.isEmpty, "not a schema migration")
        let c = loaded.configuration
        #expect(c.app.voiceDefaultsV2)
        #expect(c.profile(id: "a")?.voice == VoiceSettings(language: .de, mode: .autoSend))
        #expect(c.profile(id: "b")?.voice.mode == .autoSendEnter)
        #expect(c.profile(id: "c")?.voice.mode == .autoSend)

        // Loading the unchanged old file again gives the same result.
        #expect(try ConfigCodec.decode(old).configuration == c)

        // Once saved, the flag is in the file, and a `review` chosen afterwards stays.
        var chosen = c
        chosen.profiles[0].voice.mode = .review
        let saved = ConfigCodec.encode(chosen)
        #expect(saved.contains("voice_defaults_v2 = true"))
        let again = try ConfigCodec.decode(saved)
        #expect(again.voiceModeUpgraded.isEmpty)
        #expect(again.configuration == chosen)
        #expect(again.configuration.profile(id: "a")?.voice.mode == .review)
    }

    @Test func upgradeOnTheModel() {
        var c = Presets.defaultConfiguration
        c.profiles = [Profile(id: "a", name: "A", host: "h", user: "u", voice: VoiceSettings(mode: .review))]
        // A current config: nothing happens.
        #expect(c.upgradeVoiceDefaults().isEmpty)
        #expect(c.profiles[0].voice.mode == .review)
        c.app.voiceDefaultsV2 = false
        #expect(c.upgradeVoiceDefaults() == ["a"])
        #expect(c.profiles[0].voice.mode == .autoSend)
        #expect(c.app.voiceDefaultsV2)
        #expect(c.upgradeVoiceDefaults().isEmpty)
        // An explicit `false` in a hand-edited file is the same as no flag.
        #expect(AppSettings(voiceDefaultsV2: false).toTOML().tableValue?["voice_defaults_v2"] == nil)
    }

    @Test func importedOldFileIsUpgradedAndKeepsTheCurrentAppSettings() throws {
        var base = Presets.defaultConfiguration
        base.profiles = [Profile(id: "mine", name: "Mine", host: "h", user: "u", voice: VoiceSettings(mode: .review))]
        let old = Self.oldFile(Self.profile("theirs", voice: "mode = \"review\""))
        let merged = try base.previewImport(old, policy: .rename).result.configuration
        #expect(merged.profile(id: "theirs")?.voice.mode == .autoSend)
        // The user's own choice in the current config is not touched by an import.
        #expect(merged.profile(id: "mine")?.voice.mode == .review)
        #expect(merged.app == base.app)
    }

    // MARK: Activation

    @Test func activationRoundTrips() throws {
        let text = defaultTOML()
            + Self.profile("hold", voice: "activation = \"push_to_talk\"\nmode = \"auto_send_enter\"")
            + Self.profile("tap", voice: "activation = \"toggle\"")
        let loaded = try ConfigCodec.decode(text)
        #expect(loaded.warnings.isEmpty)
        let c = loaded.configuration
        #expect(c.profile(id: "hold")?.voice == VoiceSettings(mode: .autoSendEnter, activation: .pushToTalk))
        #expect(c.profile(id: "tap")?.voice.activation == .toggle)

        let saved = ConfigCodec.encode(c)
        // Written only when it is not the default.
        #expect(saved.components(separatedBy: "activation = ").count == 2)
        #expect(saved.contains("activation = \"push_to_talk\""))
        #expect(try ConfigCodec.decode(saved).configuration == c)
        #expect(VoiceActivation.allowedValues == ["toggle", "push_to_talk"])
    }

    @Test func unknownActivationIsAnError() {
        let found = issues(defaultTOML() + Self.profile("a", voice: "activation = \"shout\""))
        #expect(found == [
            ConfigIssue(.error, path: "profiles[0].voice.activation", "unknown value \"shout\"; allowed: toggle, push_to_talk"),
        ])
    }
}
