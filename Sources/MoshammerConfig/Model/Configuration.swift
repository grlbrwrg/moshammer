/// The whole config file, schema v1. See docs/config.md.
public struct Configuration: Sendable, Equatable {
    /// The schema version this build reads and writes.
    public static let schemaVersion = 1

    public var app: AppSettings
    public var profiles: [Profile]
    public var keyBars: [KeyBar]
    public var gestureMaps: [GestureMap]
    public var themes: [Theme]
    /// Terminal menus (`[[menus]]`, ADR 0018). A profile without a `menu` uses the one with the
    /// id `default`, and the built-in default menu when there is none (`menu(for:)`).
    public var menus: [TerminalMenu]
    /// Named Zellij key bindings, referenced by `{ zellij = "name" }` actions.
    public var zellijActions: [String: Action]
    /// `[new_hosts]`: what a host added in the app starts with (ADR 0029).
    public var newHosts: NewHostDefaults
    /// Unknown top-level keys and tables, kept on save.
    public var extra: TOMLTable

    public init(app: AppSettings = .init(), profiles: [Profile] = [], keyBars: [KeyBar] = [],
                gestureMaps: [GestureMap] = [], themes: [Theme] = [], menus: [TerminalMenu] = [],
                zellijActions: [String: Action] = [:], newHosts: NewHostDefaults = .init(), extra: TOMLTable = [:]) {
        self.app = app
        self.profiles = profiles
        self.keyBars = keyBars
        self.gestureMaps = gestureMaps
        self.themes = themes
        self.menus = menus
        self.zellijActions = zellijActions
        self.newHosts = newHosts
        self.extra = extra
    }

    public func profile(id: String) -> Profile? { profiles.first { $0.id == id } }
    public func keyBar(id: String) -> KeyBar? { keyBars.first { $0.id == id } }
    public func gestureMap(id: String) -> GestureMap? { gestureMaps.first { $0.id == id } }
    public func theme(id: String) -> Theme? { themes.first { $0.id == id } }
    public func menu(id: String) -> TerminalMenu? { menus.first { $0.id == id } }

    /// The id of the menu `profile` uses: its `menu`, or `default`.
    public func menuID(for profile: Profile) -> String { profile.menu ?? Presets.defaultMenuID }

    /// The terminal menu of `profile`: the `[[menus]]` entry it names (or the one with the id
    /// `default`), and the built-in default menu when the file has no such entry.
    public func menu(for profile: Profile) -> TerminalMenu {
        menu(id: menuID(for: profile)) ?? Presets.defaultMenu
    }

    /// The profile's key bar or gesture map has an `"open_menu"` action, so its menu can be
    /// opened without the ⋯ button.
    public func canOpenMenuWithoutButton(_ profile: Profile) -> Bool {
        let actions = (keyBar(id: profile.keyBar)?.allActions ?? [])
            + (gestureMap(id: profile.gestures).map { Array($0.actions.values) } ?? [])
        return actions.flatMap(\.flattened).contains { $0.kind == .openMenu }
    }

    /// `action` with `{ zellij = "…" }` references replaced by their `[zellij_actions]` definitions.
    public func resolve(_ action: Action) -> Action { action.resolvingZellij(zellijActions) }
}

/// `[app]`: settings that are not per profile.
public struct AppSettings: Sendable, Equatable {
    /// Face ID lock after the app was in the background this long (ADR 0003). 0 = every time.
    public var lockTimeoutSeconds: Int
    /// `false` turns the app lock off entirely. Optional in the file; default `true`.
    public var lockEnabled: Bool
    public var linkOpenMode: LinkOpenMode
    /// Profile id to open on launch.
    public var defaultProfile: String?
    /// A light tap when a key bar button is pressed. Optional in the file; default `true`.
    public var keybarHaptics: Bool
    /// The most frames a second in which remote output is drawn (`output_fps`, 10…120; 120 =
    /// every frame of the display). Optional in the file; default 30. Local scrolling and
    /// the echo of a typed key are not limited (`OutputFrameLimiter`, ADR 0021).
    public var outputFPS: Int
    /// The file was written by a build whose default "after dictation" is to send at once
    /// (`voice.mode = "auto_send"`). Earlier builds wrote `mode = "review"` into every profile,
    /// chosen or not; a file without this flag gets its `review` profiles changed to
    /// `auto_send` once, on load (`Configuration.upgradeVoiceDefaults`). Written when `true`.
    public var voiceDefaultsV2: Bool
    /// Offers walking mode: summaries from agents in Zellij panes are read aloud and answered
    /// by voice (ADR 0023). Optional in the file; default `false`.
    public var walkingMode: Bool
    /// In walking mode, repeats a spoken message before it is sent; "cancel" or the headphone
    /// button drops it. Optional in the file; default `false`.
    public var walkingReadBack: Bool
    /// How fast walking mode speaks, as a multiple of the system's normal pace
    /// (`walking_speech_rate`, 0.5…2). Optional in the file; default 1.
    public var walkingSpeechRate: Double
    public static let allowedWalkingSpeechRate = 0.5...2.0
    /// When saying "stop" ends walking mode's read-out (`walking_talk_over`). Optional in the
    /// file; default `headphones`.
    public var walkingTalkOver: WalkingTalkOver
    /// `[app.walking_voices]`: in walking mode, the voice that reads a Zellij tab's or session's
    /// agents. Key: `"<zellij session>/<tab name>"` for a tab, `"<zellij session>"` for a whole
    /// session (a tab's entry wins over its session's). Value: an iOS speech voice identifier.
    /// Optional in the file; default empty.
    public var walkingVoices: [String: String]
    public var extra: TOMLTable

    public init(lockTimeoutSeconds: Int = 60, lockEnabled: Bool = true, linkOpenMode: LinkOpenMode = .inApp,
                defaultProfile: String? = nil, keybarHaptics: Bool = true, outputFPS: Int = AppSettings.defaultOutputFPS,
                voiceDefaultsV2: Bool = true, walkingMode: Bool = false, walkingReadBack: Bool = false,
                walkingSpeechRate: Double = 1, walkingTalkOver: WalkingTalkOver = .headphones,
                walkingVoices: [String: String] = [:], extra: TOMLTable = [:]) {
        self.lockTimeoutSeconds = lockTimeoutSeconds
        self.lockEnabled = lockEnabled
        self.linkOpenMode = linkOpenMode
        self.defaultProfile = defaultProfile
        self.keybarHaptics = keybarHaptics
        self.outputFPS = outputFPS
        self.voiceDefaultsV2 = voiceDefaultsV2
        self.walkingMode = walkingMode
        self.walkingReadBack = walkingReadBack
        self.walkingSpeechRate = walkingSpeechRate
        self.walkingTalkOver = walkingTalkOver
        self.walkingVoices = walkingVoices
        self.extra = extra
    }
}

extension AppSettings {
    public static let defaultOutputFPS = 30
    public static let allowedOutputFPS = 10...120
}

extension Configuration {
    /// The one-time change of the voice default (ADR 0012, Changes): in a config from before
    /// `app.voice_defaults_v2`, every profile whose mode is `review` becomes `auto_send`, and
    /// the flag is set, so that a `review` chosen afterwards stays. Such a file cannot tell a
    /// chosen `review` from the old default, which was always written out.
    ///
    /// Not a schema migration: nothing in the file's format changes, and the file is rewritten
    /// only by the next ordinary save.
    /// - Returns: the ids of the profiles that were changed.
    @discardableResult
    public mutating func upgradeVoiceDefaults() -> [String] {
        guard !app.voiceDefaultsV2 else { return [] }
        app.voiceDefaultsV2 = true
        var changed: [String] = []
        for index in profiles.indices where profiles[index].voice.mode == .review {
            profiles[index].voice.mode = .autoSend
            changed.append(profiles[index].id)
        }
        return changed
    }
}

// MARK: - TOML

extension Configuration {
    /// Decodes a (migrated) document. `schema_version` is checked by the caller, not here.
    static func decode(_ doc: TOMLTable, log: IssueLog) -> Configuration {
        var r = TableReader(doc, path: "", log: log)
        _ = r.raw("schema_version")
        let app = AppSettings.decode(r.table("app") ?? [:], path: "app", log: log)
        let profiles: [Profile] = decodeArray(&r, "profiles", log: log, Profile.decode)
        let keyBars: [KeyBar] = decodeArray(&r, "keybars", log: log, KeyBar.decode)
        let gestureMaps: [GestureMap] = decodeArray(&r, "gesture_maps", log: log, GestureMap.decode)
        let themes: [Theme] = decodeArray(&r, "themes", log: log, Theme.decode)
        let menus: [TerminalMenu] = decodeArray(&r, "menus", log: log, TerminalMenu.decode)
        var zellij: [String: Action] = [:]
        let zellijTable = r.table("zellij_actions") ?? [:]
        for name in zellijTable.keys.sorted() {
            zellij[name] = Action.decode(zellijTable[name]!, path: Path.key("zellij_actions", name), log: log) ?? .placeholder
        }
        let newHosts = NewHostDefaults.decode(r.table("new_hosts") ?? [:], path: "new_hosts", log: log)
        return Configuration(app: app, profiles: profiles, keyBars: keyBars, gestureMaps: gestureMaps, themes: themes,
                             menus: menus, zellijActions: zellij, newHosts: newHosts, extra: r.extra())
    }

    private static func decodeArray<T>(
        _ r: inout TableReader, _ key: String, log: IssueLog, _ decode: (TOMLTable, String, IssueLog) -> T
    ) -> [T] {
        let base = r.at(key)
        // Elements are never dropped, so that indices in validation paths match the file. Issues
        // under a path that already has an error are removed by `ConfigCodec.dedupe`.
        return (r.array(key) ?? []).enumerated().map { i, v in
            let p = Path.index(base, i)
            if v.tableValue == nil { log.error(p, "must be a table") }
            return decode(v.tableValue ?? [:], p, log)
        }
    }

    func toTOML() -> TOMLTable {
        var t: TOMLTable = [
            "schema_version": .integer(Int64(Self.schemaVersion)),
            "app": app.toTOML(),
        ]
        if !profiles.isEmpty { t["profiles"] = .array(profiles.map { $0.toTOML() }) }
        if !keyBars.isEmpty { t["keybars"] = .array(keyBars.map { $0.toTOML() }) }
        if !gestureMaps.isEmpty { t["gesture_maps"] = .array(gestureMaps.map { $0.toTOML() }) }
        if !themes.isEmpty { t["themes"] = .array(themes.map { $0.toTOML() }) }
        if !menus.isEmpty { t["menus"] = .array(menus.map { $0.toTOML() }) }
        if !zellijActions.isEmpty { t["zellij_actions"] = .table(zellijActions.mapValues { $0.toTOML() }) }
        // Written only when set, so files from before the table existed stay byte-identical.
        if !newHosts.isEmpty { t["new_hosts"] = newHosts.toTOML() }
        return extra.merging(known: t)
    }

    /// Which tables are written inline: actions, key bar buttons and menu items. Everything else becomes a
    /// `[section]` or `[[array]]`.
    static let emitter = TOMLEmitter { path in
        switch path.count {
        case 2:
            // zellij_actions.<name>, gesture_maps.<gesture>, menus.items
            return path[0] == "zellij_actions" || path[0] == "gesture_maps" || path == ["menus", "items"]
        case 3:
            // keybars.pages.buttons, profiles.scroll.up/down, new_hosts.scroll.up/down
            return path == ["keybars", "pages", "buttons"]
                || ((path[0] == "profiles" || path[0] == "new_hosts") && path[1] == "scroll")
        default:
            return false
        }
    }
}

extension AppSettings {
    static func decode(_ t: TOMLTable, path: String, log: IssueLog) -> AppSettings {
        var r = TableReader(t, path: path, log: log)
        // An entry that is not a string is an error and is left out; empty keys and values are
        // kept for `validate`.
        var voices: [String: String] = [:]
        let voicesPath = r.at("walking_voices")
        for (key, value) in r.table("walking_voices") ?? [:] {
            if case .string(let voice) = value {
                voices[key] = voice
            } else {
                log.error(Path.key(voicesPath, key), "must be a string (a voice identifier), found \(value.typeName)")
            }
        }
        return AppSettings(lockTimeoutSeconds: r.int("lock_timeout_seconds", default: 60),
                           lockEnabled: r.bool("lock_enabled", default: true),
                           linkOpenMode: r.enumValue("link_open_mode", default: .inApp),
                           defaultProfile: r.string("default_profile"),
                           keybarHaptics: r.bool("keybar_haptics", default: true),
                           outputFPS: r.int("output_fps", default: defaultOutputFPS),
                           voiceDefaultsV2: r.bool("voice_defaults_v2", default: false),
                           walkingMode: r.bool("walking_mode", default: false),
                           walkingReadBack: r.bool("walking_read_back", default: false),
                           walkingSpeechRate: r.double("walking_speech_rate", default: 1),
                           walkingTalkOver: r.enumValue("walking_talk_over", default: .headphones),
                           walkingVoices: voices, extra: r.extra())
    }

    func toTOML() -> AnyTOML {
        var t: TOMLTable = ["lock_timeout_seconds": .integer(Int64(lockTimeoutSeconds)),
                            "lock_enabled": .boolean(lockEnabled),
                            "link_open_mode": .string(linkOpenMode.rawValue)]
        if let defaultProfile { t["default_profile"] = .string(defaultProfile) }
        // Written only when off, so files from before the setting existed stay byte-identical.
        if !keybarHaptics { t["keybar_haptics"] = .boolean(false) }
        if outputFPS != Self.defaultOutputFPS { t["output_fps"] = .integer(Int64(outputFPS)) }
        if voiceDefaultsV2 { t["voice_defaults_v2"] = .boolean(true) }
        // Written only when on, so files from before the settings existed stay byte-identical.
        if walkingMode { t["walking_mode"] = .boolean(true) }
        if walkingReadBack { t["walking_read_back"] = .boolean(true) }
        if walkingTalkOver != .headphones { t["walking_talk_over"] = .string(walkingTalkOver.rawValue) }
        if walkingSpeechRate != 1 { t["walking_speech_rate"] = .float(walkingSpeechRate) }
        // The emitter sorts the keys, so the file is stable.
        if !walkingVoices.isEmpty { t["walking_voices"] = .table(walkingVoices.mapValues { .string($0) }) }
        return .table(extra.merging(known: t))
    }
}
