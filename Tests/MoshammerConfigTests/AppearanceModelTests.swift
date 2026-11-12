import Testing
@testable import MoshammerConfig

@Suite struct AppearanceModelTests {
    // MARK: Theme presets

    @Test func everyThemePresetIsValidAndRoundTrips() throws {
        #expect(Presets.themePresets.count == 8)
        #expect(Set(Presets.themePresets.map(\.id)).count == Presets.themePresets.count)
        for theme in Presets.themePresets {
            let config = Configuration(themes: [theme])
            #expect(config.validate().isEmpty, "\(theme.id): \(config.validate())")
            #expect(theme.palette.count == 16)
            #expect(theme.palette.allSatisfy { RGBColor(hex: $0) != nil })
            let text = try #require(config.exportTheme(id: theme.id))
            #expect(try Configuration().importing(text).configuration.themes == [theme])
        }
    }

    @Test func presetColoursAreTheSchemesOwn() {
        // Spot checks against the published palettes.
        #expect(Presets.gruvboxDark.background == "#282828")
        #expect(Presets.gruvboxDark.palette[1] == "#cc241d")
        #expect(Presets.gruvboxDark.palette[9] == "#fb4934")
        #expect(Presets.nord.background == "#2e3440")
        #expect(Presets.nord.palette[4] == "#81a1c1")
        #expect(Presets.nord.palette[14] == "#8fbcbb")
        #expect(Presets.tokyoNight.background == "#1a1b26")
        #expect(Presets.tokyoNight.palette[4] == "#7aa2f7")
        #expect(Presets.catppuccinMocha.background == "#1e1e2e")
        #expect(Presets.catppuccinMocha.palette[1] == "#f38ba8")
        #expect(Presets.catppuccinLatte.background == "#eff1f5")
        #expect(Presets.catppuccinLatte.foreground == "#4c4f69")
    }

    @Test func freshInstallThemesAreUnchanged() {
        #expect(Presets.themes.map(\.id) == ["dracula", "solarized-dark", "solarized-light"])
        #expect(Presets.defaultConfiguration.themes == Presets.themes)
    }

    @Test func otherPresetsAreValid() {
        for bar in Presets.keyBarPresets {
            var config = Configuration()
            config.addKeyBar(preset: bar)
            #expect(config.validate().filter { $0.severity == .error }.isEmpty, "\(bar.id)")
        }
        for map in Presets.gestureMapPresets {
            var config = Configuration()
            config.addGestureMap(preset: map)
            #expect(config.validate().filter { $0.severity == .error }.isEmpty, "\(map.id)")
        }
    }

    // MARK: Hex colours

    @Test func hexParsingAndFormatting() {
        #expect(RGBColor(hex: "#1E1e2e") == RGBColor(red: 0x1e, green: 0x1e, blue: 0x2e))
        #expect(RGBColor(red: 0x1e, green: 0x0, blue: 0xff).hexString == "#1e00ff")
        #expect(RGBColor(red: 0, green: 0, blue: 0).hexString == "#000000")
        for hex in ["#000000", "#ffffff", "#0a0b0c", "#f38ba8"] {
            #expect(RGBColor(hex: hex)?.hexString == hex)
        }
        // Strict: what the file accepts.
        for bad in ["1e1e2e", "#1e1e2", "#1e1e2e0", "#gggggg", "", "#", " #000000"] {
            #expect(RGBColor(hex: bad) == nil, "\(bad)")
        }
    }

    @Test func lenientHexAcceptsWhatPeopleType() {
        #expect(RGBColor(lenientHex: "1E1E2E")?.hexString == "#1e1e2e")
        #expect(RGBColor(lenientHex: " #abc ")?.hexString == "#aabbcc")
        #expect(RGBColor(lenientHex: "fff")?.hexString == "#ffffff")
        #expect(RGBColor(lenientHex: "#282a36")?.hexString == "#282a36")
        for bad in ["", "#", "12", "#12345", "1234567", "#xyzxyz", "##000000", "rgb(0,0,0)"] {
            #expect(RGBColor(lenientHex: bad) == nil, "\(bad)")
        }
    }

    // MARK: Font families

    @Test func fontFamilyResolutionTable() {
        let jetbrains = FontCatalog.bundled[0]
        let plex = FontCatalog.bundled[1]
        let source = FontCatalog.bundled[2]
        let table: [(String, FontCatalog.Resolution)] = [
            ("system", .system), ("System", .system), ("SF Mono", .system), ("sf-mono", .system), ("monospace", .system),
            ("Menlo", .menlo), ("menlo", .menlo),
            ("JetBrains Mono", .bundled(jetbrains)), ("jetbrains-mono", .bundled(jetbrains)), ("JetBrainsMono", .bundled(jetbrains)),
            ("IBM Plex Mono", .bundled(plex)), ("ibm_plex_mono", .bundled(plex)),
            ("Source Code Pro", .bundled(source)), ("sourcecodepro", .bundled(source)),
            ("Courier New", .installed("Courier New")), ("Fira Code", .installed("Fira Code")),
            ("JetBrains Mono NL", .installed("JetBrains Mono NL")), ("", .installed("")),
        ]
        for (name, expected) in table {
            #expect(FontCatalog.resolve(name) == expected, "\(name)")
        }
    }

    @Test func bundledFamiliesNameTheirFacesAndFiles() {
        #expect(FontCatalog.bundled.map(\.name) == ["JetBrains Mono", "IBM Plex Mono", "Source Code Pro"])
        for family in FontCatalog.bundled {
            #expect(family.faces.count == 4)
            #expect(Set(family.faces).count == 4)
            #expect(family.files.count == 4)
            #expect(family.files.allSatisfy { $0.hasSuffix(".ttf") })
        }
        // PostScript names as fc-scan reports them for the files in Support/Fonts.
        #expect(FontCatalog.bundled[1].regular == "IBMPlexMono")
        #expect(FontCatalog.bundled[2].faces == ["SourceCodePro-Regular", "SourceCodePro-Bold", "SourceCodePro-It", "SourceCodePro-BoldIt"])
        #expect(FontCatalog.familyNames == ["JetBrains Mono", "IBM Plex Mono", "Source Code Pro", "Menlo", "system"])
    }

    @Test func canonicalAndDisplayNames() {
        #expect(FontCatalog.canonicalName("jetbrains-mono") == "JetBrains Mono")
        #expect(FontCatalog.canonicalName("SF Mono") == "system")
        #expect(FontCatalog.canonicalName("menlo") == "Menlo")
        #expect(FontCatalog.canonicalName("Fira Code") == "Fira Code")
        #expect(FontCatalog.displayName("system") == "System (SF Mono)")
        #expect(FontCatalog.displayName("ibm plex mono") == "IBM Plex Mono")
        #expect(FontCatalog.isKnown("Source Code Pro"))
        #expect(!FontCatalog.isKnown("Comic Mono"))
    }

    @Test func unknownFontFamilyIsAWarningNotAnError() throws {
        var config = Presets.defaultConfiguration
        config.themes[0].fontFamily = "Comic Mono"
        let issues = config.validate()
        #expect(issues.map(\.severity) == [.warning])
        #expect(issues.map(\.path) == ["themes[0].font_family"])
        #expect(issues[0].message.contains("JetBrains Mono"))
        // It still loads and saves.
        let loaded = try load(ConfigCodec.encode(config))
        #expect(loaded.configuration == config)
        #expect(loaded.warnings.map(\.path) == ["themes[0].font_family"])

        for known in FontCatalog.familyNames + ["jetbrains-mono", "SF Mono"] {
            config.themes[0].fontFamily = known
            #expect(config.validate().isEmpty, "\(known)")
        }
        config.themes[0].fontFamily = ""
        #expect(errorPaths(config.validate()) == ["themes[0].font_family"])
    }

    // MARK: themes.selection

    @Test func themeSelectionColourIsOptionalAndRoundTrips() throws {
        #expect(Presets.themePresets.allSatisfy { $0.selection == nil })
        // Not written when unset, so existing files stay byte-identical.
        #expect(!ConfigCodec.encode(Presets.defaultConfiguration).contains("selection"))
        #expect(try load(defaultTOML()).configuration.themes[0].selection == nil)

        var config = Presets.defaultConfiguration
        config.themes[0].selection = "#44475a"
        let text = ConfigCodec.encode(config)
        #expect(text.contains("selection = \"#44475a\""))
        let loaded = try load(text)
        #expect(loaded.configuration == config)
        #expect(loaded.warnings.isEmpty)
    }

    @Test func themeSelectionColourIsValidated() {
        var config = Presets.defaultConfiguration
        config.themes[1].selection = "blue"
        #expect(errorPaths(config.validate()) == ["themes[1].selection"])
        config.themes[1].selection = ""
        #expect(errorPaths(config.validate()) == ["themes[1].selection"])
        config.themes[1].selection = "#ABCDEF"
        #expect(config.validate().isEmpty)
        #expect(errorPaths(issues(defaultTOML().replacingOccurrences(
            of: "cursor = \"#f8f8f2\"\n", with: "cursor = \"#f8f8f2\"\nselection = 7\n"))) == ["themes[0].selection"])
    }

    // MARK: app.output_fps

    @Test func outputFPSDefaultsToThirtyAndRoundTrips() throws {
        #expect(AppSettings().outputFPS == 30)
        #expect(try load(defaultTOML()).configuration.app.outputFPS == 30)
        // Not written while it is the default: older files stay byte-identical.
        #expect(!ConfigCodec.encode(Presets.defaultConfiguration).contains("output_fps"))

        var config = Presets.defaultConfiguration
        config.app.outputFPS = 60
        let text = ConfigCodec.encode(config)
        #expect(text.contains("output_fps = 60"))
        #expect(try load(text).configuration.app.outputFPS == 60)

        for bad in ["5", "240", "\"fast\""] {
            #expect(errorPaths(issues(defaultTOML().replacingOccurrences(of: "[app]\n", with: "[app]\noutput_fps = \(bad)\n")))
                == ["app.output_fps"])
        }
    }

    // MARK: app.keybar_haptics

    @Test func keybarHapticsDefaultsToOnAndRoundTrips() throws {
        #expect(AppSettings().keybarHaptics)
        #expect(try load(defaultTOML()).configuration.app.keybarHaptics)
        // The default is not written, so existing files stay byte-identical.
        #expect(!ConfigCodec.encode(Presets.defaultConfiguration).contains("keybar_haptics"))

        var config = Presets.defaultConfiguration
        config.app.keybarHaptics = false
        let text = ConfigCodec.encode(config)
        #expect(text.contains("keybar_haptics = false"))
        let loaded = try load(text)
        #expect(loaded.configuration == config)
        #expect(loaded.warnings.isEmpty)

        let on = try load(defaultTOML().replacingOccurrences(of: "[app]\n", with: "[app]\nkeybar_haptics = true\n"))
        #expect(on.configuration.app.keybarHaptics)
        #expect(on.warnings.isEmpty)
        #expect(errorPaths(issues(defaultTOML().replacingOccurrences(of: "[app]\n", with: "[app]\nkeybar_haptics = \"yes\"\n")))
            == ["app.keybar_haptics"])
    }
}
