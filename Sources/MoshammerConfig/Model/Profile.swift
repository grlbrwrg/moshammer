/// A host profile (`[[profiles]]`).
public struct Profile: Sendable, Equatable, Identifiable {
    /// Stable id, referenced by `app.default_profile`. Letters, digits, `-` and `_`.
    public var id: String
    public var name: String
    public var host: String
    public var port: Int
    public var user: String
    public var transport: TransportKind
    /// Id of a key in the app's key store; `nil` = password or agent-less auth.
    public var sshKey: String?
    /// Run after login. Empty = plain shell. Default: `zellij attach -c <id>`.
    public var startupCommand: String
    /// Id of a `[[keybars]]` entry.
    public var keyBar: String
    /// Id of a `[[gesture_maps]]` entry.
    public var gestures: String
    /// Id of a `[[themes]]` entry.
    public var theme: String
    /// Id of a `[[menus]]` entry: the terminal's ⋯ menu. `nil` = the menu with the id
    /// `default`, or the built-in default menu (`Configuration.menu(for:)`).
    public var menu: String?
    /// OSC 52 *set clipboard* policy. Read requests are never honoured.
    public var clipboardOSC52: ClipboardPolicy
    /// Ask before pasting text that contains a line break.
    public var pasteConfirmMultiline: Bool
    public var scroll: ScrollSettings
    public var voice: VoiceSettings
    public var mosh: MoshSettings
    public var extra: TOMLTable

    public init(
        id: String, name: String, host: String, port: Int = 22, user: String, transport: TransportKind = .ssh,
        sshKey: String? = nil, startupCommand: String? = nil,
        keyBar: String = Presets.claudeZellijKeyBarID, gestures: String = Presets.defaultGestureMapID,
        theme: String = Presets.defaultThemeID, menu: String? = nil, clipboardOSC52: ClipboardPolicy = .ask,
        pasteConfirmMultiline: Bool = true, scroll: ScrollSettings = .init(), voice: VoiceSettings = .init(),
        mosh: MoshSettings = .init(), extra: TOMLTable = [:]
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.user = user
        self.transport = transport
        self.sshKey = sshKey
        self.startupCommand = startupCommand ?? Self.defaultStartupCommand(id: id)
        self.keyBar = keyBar
        self.gestures = gestures
        self.theme = theme
        self.menu = menu
        self.clipboardOSC52 = clipboardOSC52
        self.pasteConfirmMultiline = pasteConfirmMultiline
        self.scroll = scroll
        self.voice = voice
        self.mosh = mosh
        self.extra = extra
    }

    /// Uses the profile id as the Zellij session name: ids are restricted to shell-safe characters.
    public static func defaultStartupCommand(id: String) -> String { "zellij attach -c \(id)" }
}

public struct ScrollSettings: Sendable, Equatable {
    public var mode: ScrollMode
    /// Finger travel in points per scroll step (one wheel event or one `up`/`down` action).
    public var pixelsPerStep: Double
    /// Multiplier applied to fast flicks; 1.0 = linear.
    public var acceleration: Double
    /// Sent per step up in `keys` mode.
    public var up: Action?
    /// Sent per step down in `keys` mode.
    public var down: Action?
    public var extra: TOMLTable

    public init(mode: ScrollMode = .wheel, pixelsPerStep: Double = 20, acceleration: Double = 1.0,
                up: Action? = nil, down: Action? = nil, extra: TOMLTable = [:]) {
        self.mode = mode
        self.pixelsPerStep = pixelsPerStep
        self.acceleration = acceleration
        self.up = up
        self.down = down
        self.extra = extra
    }
}

public struct VoiceSettings: Sendable, Equatable {
    public var language: VoiceLanguage
    public var mode: VoiceMode
    /// How the mic key works: tap to start and stop, or hold to talk.
    public var activation: VoiceActivation
    public var extra: TOMLTable

    public init(language: VoiceLanguage = .en, mode: VoiceMode = .autoSend, activation: VoiceActivation = .toggle,
                extra: TOMLTable = [:]) {
        self.language = language
        self.mode = mode
        self.activation = activation
        self.extra = extra
    }
}

/// An inclusive UDP port range for `mosh-server -p first:last`.
public struct UDPPortRange: Sendable, Equatable {
    public var first: Int
    public var last: Int
    public init(_ first: Int, _ last: Int) {
        self.first = first
        self.last = last
    }
}

public struct MoshSettings: Sendable, Equatable {
    /// Replaces `mosh-server` in the bootstrap command (e.g. a full path). `nil` = `mosh-server`.
    public var serverCommand: String?
    public var udpPortRange: UDPPortRange?
    /// Passed as `-l LANG=<locale>`.
    public var locale: String
    /// Show typed characters before the server confirms them (`prediction`, ADR 0020).
    public var prediction: MoshPredictionMode
    public var extra: TOMLTable

    public static let defaultLocale = "en_US.UTF-8"

    public init(serverCommand: String? = nil, udpPortRange: UDPPortRange? = nil,
                locale: String = MoshSettings.defaultLocale, prediction: MoshPredictionMode = .adaptive,
                extra: TOMLTable = [:]) {
        self.serverCommand = serverCommand
        self.udpPortRange = udpPortRange
        self.locale = locale
        self.prediction = prediction
        self.extra = extra
    }
}

// MARK: - TOML

extension Profile {
    static func decode(_ t: TOMLTable, path: String, log: IssueLog) -> Profile {
        var r = TableReader(t, path: path, log: log)
        let id = r.requiredString("id", what: "every profile needs a stable id such as \"devbox\"")
        let scroll = ScrollSettings.decode(r.table("scroll") ?? [:], path: r.at("scroll"), log: log)
        let voice = VoiceSettings.decode(r.table("voice") ?? [:], path: r.at("voice"), log: log)
        let mosh = MoshSettings.decode(r.table("mosh") ?? [:], path: r.at("mosh"), log: log)
        return Profile(
            id: id,
            name: r.string("name", default: id),
            host: r.requiredString("host", what: "every profile needs a host name or address"),
            port: r.int("port", default: 22),
            user: r.requiredString("user", what: "every profile needs a user name"),
            transport: r.enumValue("transport", default: .ssh),
            sshKey: r.string("ssh_key"),
            startupCommand: r.string("startup_command"),
            keyBar: r.string("keybar", default: Presets.claudeZellijKeyBarID),
            gestures: r.string("gestures", default: Presets.defaultGestureMapID),
            theme: r.string("theme", default: Presets.defaultThemeID),
            menu: r.string("menu"),
            clipboardOSC52: r.enumValue("clipboard_osc52", default: .ask),
            pasteConfirmMultiline: r.bool("paste_confirm_multiline", default: true),
            scroll: scroll, voice: voice, mosh: mosh,
            extra: r.extra()
        )
    }

    func toTOML() -> AnyTOML {
        var t: TOMLTable = [
            "id": .string(id), "name": .string(name), "host": .string(host), "port": .integer(Int64(port)),
            "user": .string(user), "transport": .string(transport.rawValue),
            "startup_command": .string(startupCommand), "keybar": .string(keyBar), "gestures": .string(gestures),
            "theme": .string(theme), "clipboard_osc52": .string(clipboardOSC52.rawValue),
            "paste_confirm_multiline": .boolean(pasteConfirmMultiline),
            "scroll": scroll.toTOML(), "voice": voice.toTOML(), "mosh": mosh.toTOML(),
        ]
        if let sshKey { t["ssh_key"] = .string(sshKey) }
        // Written only when set, so files from before menus existed stay byte-identical.
        if let menu { t["menu"] = .string(menu) }
        // Likewise: only when it is not the default.
        return .table(extra.merging(known: t))
    }
}

extension ScrollSettings {
    static func decode(_ t: TOMLTable, path: String, log: IssueLog) -> ScrollSettings {
        var r = TableReader(t, path: path, log: log)
        return ScrollSettings(
            mode: r.enumValue("mode", default: .wheel),
            pixelsPerStep: r.double("pixels_per_step", default: 20),
            acceleration: r.double("acceleration", default: 1.0),
            up: r.raw("up").map { Action.decode($0, path: r.at("up"), log: log) ?? .placeholder },
            down: r.raw("down").map { Action.decode($0, path: r.at("down"), log: log) ?? .placeholder },
            extra: r.extra()
        )
    }

    func toTOML() -> AnyTOML {
        var t: TOMLTable = [
            "mode": .string(mode.rawValue), "pixels_per_step": .float(pixelsPerStep),
            "acceleration": .float(acceleration),
        ]
        if let up { t["up"] = up.toTOML() }
        if let down { t["down"] = down.toTOML() }
        return .table(extra.merging(known: t))
    }
}

extension VoiceSettings {
    static func decode(_ t: TOMLTable, path: String, log: IssueLog) -> VoiceSettings {
        var r = TableReader(t, path: path, log: log)
        return VoiceSettings(language: r.enumValue("language", default: .en), mode: r.enumValue("mode", default: .autoSend),
                             activation: r.enumValue("activation", default: .toggle), extra: r.extra())
    }

    func toTOML() -> AnyTOML {
        var t: TOMLTable = ["language": .string(language.rawValue), "mode": .string(mode.rawValue)]
        // Written only when it is not the default, so files from before the setting existed
        // stay byte-identical.
        if activation != .toggle { t["activation"] = .string(activation.rawValue) }
        return .table(extra.merging(known: t))
    }
}

extension Profile {
    /// `mosh.prediction`.
    public var moshPrediction: MoshPredictionMode {
        get { mosh.prediction }
        set { mosh.prediction = newValue }
    }
}

extension MoshSettings {
    static func decode(_ t: TOMLTable, path: String, log: IssueLog) -> MoshSettings {
        var r = TableReader(t, path: path, log: log)
        var range: UDPPortRange?
        if let a = r.array("udp_port_range") {
            if a.count == 2, let lo = a[0].integerValue, let hi = a[1].integerValue {
                range = UDPPortRange(Int(clamping: lo), Int(clamping: hi))
            } else {
                log.error(r.at("udp_port_range"), "must be two port numbers, e.g. [60001, 60010]")
            }
        }
        return MoshSettings(serverCommand: r.string("server_command"), udpPortRange: range,
                            locale: r.string("locale", default: MoshSettings.defaultLocale),
                            prediction: r.enumValue("prediction", default: .adaptive), extra: r.extra())
    }

    func toTOML() -> AnyTOML {
        var t: TOMLTable = ["locale": .string(locale)]
        // Written only when it is not the default.
        if prediction != .adaptive { t["prediction"] = .string(prediction.rawValue) }
        if let serverCommand { t["server_command"] = .string(serverCommand) }
        if let udpPortRange {
            t["udp_port_range"] = .array([.integer(Int64(udpPortRange.first)), .integer(Int64(udpPortRange.last))])
        }
        return .table(extra.merging(known: t))
    }
}
