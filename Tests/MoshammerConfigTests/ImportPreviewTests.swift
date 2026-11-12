import Testing
@testable import MoshammerConfig

@Suite struct ImportPreviewTests {
    static func changedBarSnippet() throws -> String {
        var other = Presets.defaultConfiguration
        other.keyBars[0].pages[0].buttons.removeLast()
        return try #require(other.exportKeyBar(id: "claude-zellij"))
    }

    @Test func exportFileNames() {
        #expect(ExportItem.wholeConfig.fileName == "moshammer-config.toml")
        #expect(ExportItem.keyBar("claude-zellij").fileName == "moshammer-keybar-claude-zellij.toml")
        #expect(ExportItem.gestureMap("default").fileName == "moshammer-gestures-default.toml")
        #expect(ExportItem.theme("dracula").fileName == "moshammer-theme-dracula.toml")
    }

    @Test func exportTextMatchesTheExportAPI() {
        let c = Presets.defaultConfiguration
        #expect(ExportItem.wholeConfig.text(in: c) == c.exportTOML())
        #expect(ExportItem.keyBar("claude-zellij").text(in: c) == c.exportKeyBar(id: "claude-zellij"))
        #expect(ExportItem.gestureMap("default").text(in: c) == c.exportGestureMap(id: "default"))
        #expect(ExportItem.theme("dracula").text(in: c) == c.exportTheme(id: "dracula"))
        #expect(ExportItem.theme("nope").text(in: c) == nil)
    }

    @Test func previewOfANewThemeListsOneAddition() throws {
        let base = Presets.defaultConfiguration
        let snippet = try #require(Configuration(themes: [Presets.nord]).exportTheme(id: "nord"))
        let preview = try base.previewImport(snippet)
        #expect(!preview.isWholeConfig)
        #expect(preview.lines.map(\.id) == ["theme/nord"])
        #expect(preview.lines[0].kindTitle == "Theme")
        #expect(preview.lines[0].outcomeText == "new")
        #expect(preview.collisionCount == 0)
        #expect(preview.changeCount == 1)
        #expect(preview.summary == "1 new")
        #expect(preview.result.configuration.theme(id: "nord") == Presets.nord)
        // Nothing happened to the config that was previewed.
        #expect(base == Presets.defaultConfiguration)
    }

    @Test func collisionOutcomesFollowThePolicy() throws {
        let base = Presets.defaultConfiguration
        let snippet = try Self.changedBarSnippet()

        let rename = try base.previewImport(snippet, policy: .rename)
        #expect(rename.collisionCount == 1)
        #expect(rename.changeCount == 1)
        #expect(rename.summary == "1 renamed, 6 identical")
        let bar = try #require(rename.lines.first { $0.kind == .keyBar })
        #expect(bar.outcomeText == "exists; added as claude-zellij-2")
        #expect(bar.isCollision)
        #expect(rename.result.configuration.keyBars.map(\.id) == ["claude-zellij", "claude-zellij-2"])

        let replace = try base.previewImport(snippet, policy: .replace)
        #expect(replace.summary == "1 replaced, 6 identical")
        #expect(replace.collisionCount == 1)
        #expect(replace.result.configuration.keyBars.count == 1)
        #expect(replace.result.configuration.keyBars[0].pages[0].buttons.count == 11)

        let skip = try base.previewImport(snippet, policy: .skip)
        #expect(skip.summary == "1 skipped, 6 identical")
        #expect(skip.collisionCount == 1)
        #expect(skip.changeCount == 0)
        #expect(skip.result.configuration == base)
    }

    @Test func identicalImportChangesNothing() throws {
        let base = Presets.defaultConfiguration
        let preview = try base.previewImport(base.exportTOML())
        #expect(preview.isWholeConfig)
        #expect(preview.changeCount == 0)
        #expect(preview.collisionCount == 0)
        #expect(preview.result.configuration == base)
    }

    @Test func wholeConfigIsRecognised() throws {
        #expect(Configuration.looksLikeWholeConfig(defaultTOML()))
        #expect(Configuration.looksLikeWholeConfig(defaultTOML(appending: sampleProfileTOML)))
        #expect(Configuration.looksLikeWholeConfig("[[profiles]]\nid = \"a\""))
        #expect(!Configuration.looksLikeWholeConfig(try #require(Presets.defaultConfiguration.exportTheme(id: "dracula"))))
        #expect(!Configuration.looksLikeWholeConfig("this is not toml ["))
    }

    @Test func errorsCarryPaths() throws {
        let bad = #"""
        [[themes]]
        id = "broken"
        foreground = "red"
        background = "#000000"
        palette = []
        """#
        do {
            _ = try Presets.defaultConfiguration.previewImport(bad)
            Issue.record("expected an error")
        } catch {
            let paths = errorPaths(error.issues)
            #expect(paths.contains("themes[3].foreground"))
            #expect(paths.contains("themes[3].palette"))
        }
        #expect(throws: ConfigError.self) { try Presets.defaultConfiguration.previewImport("not toml = [") }
    }

    @Test func replacementNeedsACompleteValidConfig() throws {
        let text = defaultTOML(appending: sampleProfileTOML)
        let loaded = try Configuration.replacement(from: text)
        #expect(loaded.configuration.profiles.map(\.id) == ["devbox", "pi"])
        // A snippet without schema_version is not a whole config.
        let snippet = try #require(Presets.defaultConfiguration.exportTheme(id: "dracula"))
            .replacingOccurrences(of: "schema_version = 1\n", with: "")
        #expect(throws: ConfigError.self) { try Configuration.replacement(from: snippet) }
        // A profile that refers to a missing theme is refused, with its path.
        let broken = text.replacingOccurrences(of: "theme = \"solarized-light\"", with: "theme = \"gone\"")
        do {
            _ = try Configuration.replacement(from: broken)
            Issue.record("expected an error")
        } catch {
            #expect(errorPaths(error.issues) == ["profiles[1].theme"])
        }
    }

    @Test func replaceEverythingKeepsABackup() throws {
        let storage = InMemoryConfigStorage()
        let store = ConfigStore(storage: storage)
        try store.save(Presets.defaultConfiguration)
        let old = try #require(storage.snapshot["config.toml"])
        let replacement = try Configuration.replacement(from: defaultTOML(appending: sampleProfileTOML)).configuration
        #expect(try store.save(replacement) == .written(backedUp: true))
        #expect(storage.snapshot["config.toml.bak"] == old)
        #expect(try store.load().config.configuration == replacement)
    }
}
