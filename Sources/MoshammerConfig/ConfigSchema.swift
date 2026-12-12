/// A reference of every table and key of `config.toml`, for coding agents that edit the
/// file on a host: it is part of the instructions the app copies (`ConfigAgentInstructions`)
/// and of docs/config-agent-guide.md, which is generated from them.
///
/// The decoders are written by hand, so this table is kept next to them rather than
/// generated. Allowed values and defaults are taken from the model (`allCases`, the
/// initialisers), and a test checks that every key the model writes appears here
/// (`ConfigSchemaTests`). The prose reference is docs/config.md.
public enum ConfigSchema {
    public struct Field: Sendable, Equatable {
        public var name: String
        /// `string`, `integer`, `number`, `boolean`, `action`, `array of …`, `table`.
        public var type: String
        /// The values an enum-like string may take; empty when free.
        public var allowed: [String]
        /// The default as TOML, `required`, or `none` (the key may be left out).
        public var defaultValue: String
        public var notes: String

        init(_ name: String, _ type: String, allowed: [String] = [], default defaultValue: String, _ notes: String = "") {
            self.name = name
            self.type = type
            self.allowed = allowed
            self.defaultValue = defaultValue
            self.notes = notes
        }
    }

    public struct Table: Sendable, Equatable {
        /// As written in the file: `[app]`, `[[profiles]]`, `[profiles.scroll]`.
        public var header: String
        /// The TOML key path of the table; empty for the top level.
        public var path: [String]
        public var summary: String
        public var fields: [Field]
        /// The table's keys are names chosen by the user: `[zellij_actions]` (each value is an
        /// action) and `[app.walking_voices]` (each value is a string).
        public var hasFreeKeys = false
    }

    private static func values<E: ConfigEnum>(_: E.Type) -> [String] { E.allowedValues }
    private static func quoted(_ s: String) -> String { TOMLEmitter.quote(s) }

    public static let idRule = "letters, digits, - and _; unique in its list; other entries refer to it"

    public static let tables: [Table] = {
        let app = AppSettings()
        let profile = Profile(id: "ID", name: "", host: "", user: "")
        let theme = Theme(id: "", name: "", foreground: "", background: "", cursor: "", palette: [])
        let defaultMenu = TerminalMenu(id: "", name: "", items: [])
        return [
            Table(header: "(top level)", path: [], summary: "The whole file.", fields: [
                Field("schema_version", "integer", default: "required",
                      "Currently \(Configuration.schemaVersion). Never change it by hand."),
                Field("app", "table", default: "defaults", "App-wide settings."),
                Field("zellij_actions", "table", default: "none", "Named Zellij key bindings."),
                Field("profiles", "array of tables", default: "none", "Hosts: [[profiles]]."),
                Field("keybars", "array of tables", default: "none", "Key bars: [[keybars]]."),
                Field("gesture_maps", "array of tables", default: "none", "Gesture maps: [[gesture_maps]]."),
                Field("themes", "array of tables", default: "none", "Fonts and colours: [[themes]]."),
                Field("menus", "array of tables", default: "none (the built-in default menu)",
                      "Terminal menus: [[menus]]."),
                Field("new_hosts", "table", default: "none",
                      "What a host added in the app starts with: [new_hosts]."),
            ]),
            Table(header: "[app]", path: ["app"], summary: "App-wide settings.", fields: [
                Field("lock_timeout_seconds", "integer", default: "\(app.lockTimeoutSeconds)",
                      "Face ID again after this long in the background; 0 = always; must be >= 0."),
                Field("lock_enabled", "boolean", default: "\(app.lockEnabled)", "false turns the app lock off."),
                Field("link_open_mode", "string", allowed: values(LinkOpenMode.self),
                      default: quoted(app.linkOpenMode.rawValue), "What a tap on a link does."),
                Field("default_profile", "string", default: "none", "A profile id."),
                Field("keybar_haptics", "boolean", default: "\(app.keybarHaptics)", "A light tap for every key bar press."),
                Field("output_fps", "integer", default: "\(app.outputFPS)",
                      "The most frames a second in which remote output is drawn; 10 to 120, 120 = no limit. Lower saves battery; typing and local scrolling are not limited."),
                Field("voice_defaults_v2", "boolean", default: "true (written by the app)",
                      "A marker, not a setting. Keep it as it is."),
                Field("walking_mode", "boolean", default: "\(app.walkingMode)",
                      "Offers walking mode: what Claude Code says in Zellij panes is read aloud and answered by voice (ADR 0023, 0024)."),
                Field("walking_read_back", "boolean", default: "\(app.walkingReadBack)",
                      "In walking mode, repeats a spoken message before it is sent; \"cancel\" or the headphone button drops it."),
                Field("walking_speech_rate", "number", default: "1",
                      "How fast walking mode speaks, as a multiple of the normal pace; 0.5 to 2."),
                Field("walking_talk_over", "string", allowed: values(WalkingTalkOver.self),
                      default: quoted(app.walkingTalkOver.rawValue),
                      "In walking mode, saying \"stop\" while an agent is read out ends that turn, like the headphone button, and the microphone opens for your reply. \"headphones\": only with headphones (on the speaker the microphone hears the read-out itself)."),
                Field("walking_voices", "table", default: "none", "Voices for walking mode: [app.walking_voices]."),
            ]),
            Table(header: "[app.walking_voices]", path: ["app", "walking_voices"],
                  summary: "\"<zellij session>/<tab name>\" = \"<voice identifier>\", or \"<zellij session>\" = \"<voice identifier>\" for a whole session. In walking mode, the voice that reads a Zellij tab's or session's agents. A tab's entry wins over its session's. Voices are chosen on the walking mode start screen.",
                  fields: [], hasFreeKeys: true),
            Table(header: "[zellij_actions]", path: ["zellij_actions"],
                  summary: "name = action. Names follow the id rule. Only key, text and sequence actions. Referred to as { zellij = \"name\" }.",
                  fields: [], hasFreeKeys: true),
            Table(header: "[[profiles]]", path: ["profiles"], summary: "One host.", fields: [
                Field("id", "string", default: "required", "Stable id (\(idRule)). Do not change the id of an existing host: its saved password and open sessions go by it."),
                Field("name", "string", default: "the id", "Display name."),
                Field("host", "string", default: "required", "Host name or address."),
                Field("port", "integer", default: "\(profile.port)", "1-65535."),
                Field("user", "string", default: "required"),
                Field("transport", "string", allowed: values(TransportKind.self), default: quoted(profile.transport.rawValue)),
                Field("ssh_key", "string", default: "none",
                      "Id of a key in the app's key store. Omit for password sign-in. Never a key file or key text."),
                Field("startup_command", "string", default: quoted(Profile.defaultStartupCommand(id: "<id>")),
                      "Run after login. \"\" = plain shell."),
                Field("keybar", "string", default: quoted(profile.keyBar), "A [[keybars]] id."),
                Field("gestures", "string", default: quoted(profile.gestures), "A [[gesture_maps]] id."),
                Field("theme", "string", default: quoted(profile.theme), "A [[themes]] id."),
                Field("menu", "string", default: quoted(Presets.defaultMenuID),
                      "A [[menus]] id: the terminal's ⋯ menu. Without a [[menus]] entry with the id \"\(Presets.defaultMenuID)\" the built-in default menu is used."),
                Field("clipboard_osc52", "string", allowed: values(ClipboardPolicy.self),
                      default: quoted(profile.clipboardOSC52.rawValue), "May a remote program set the iPhone clipboard."),
                Field("paste_confirm_multiline", "boolean", default: "\(profile.pasteConfirmMultiline)",
                      "Ask before pasting text with line breaks."),
                Field("scroll", "table", default: "defaults", "[profiles.scroll]"),
                Field("voice", "table", default: "defaults", "[profiles.voice]"),
                Field("mosh", "table", default: "defaults", "[profiles.mosh]"),
            ]),
            Table(header: "[profiles.scroll]", path: ["profiles", "scroll"], summary: "How a vertical drag scrolls.", fields: [
                Field("mode", "string", allowed: values(ScrollMode.self), default: quoted(profile.scroll.mode.rawValue),
                      "wheel = mouse-wheel events (right for Zellij); keys = send up/down; scrollback = local, SSH only."),
                Field("pixels_per_step", "number", default: TOMLEmitter.float(profile.scroll.pixelsPerStep), "> 0."),
                Field("acceleration", "number", default: TOMLEmitter.float(profile.scroll.acceleration), "> 0."),
                Field("up", "action", default: "none", "Required when mode = \"keys\"."),
                Field("down", "action", default: "none", "Required when mode = \"keys\"."),
            ]),
            Table(header: "[profiles.voice]", path: ["profiles", "voice"], summary: "Voice input.", fields: [
                Field("language", "string", allowed: values(VoiceLanguage.self), default: quoted(profile.voice.language.rawValue)),
                Field("mode", "string", allowed: values(VoiceMode.self), default: quoted(profile.voice.mode.rawValue),
                      "What happens with the text when a dictation ends."),
                Field("activation", "string", allowed: values(VoiceActivation.self),
                      default: quoted(profile.voice.activation.rawValue)),
            ]),
            Table(header: "[profiles.mosh]", path: ["profiles", "mosh"], summary: "Only used with transport = \"mosh\".", fields: [
                Field("server_command", "string", default: "none (mosh-server)", "Replaces mosh-server, e.g. a full path."),
                Field("udp_port_range", "array of 2 integers", default: "none", "[first, last], e.g. [60001, 60010]."),
                Field("locale", "string", default: quoted(MoshSettings.defaultLocale), "Passed as LANG."),
                Field("prediction", "string", allowed: values(MoshPredictionMode.self),
                      default: quoted(profile.moshPrediction.rawValue),
                      "Local echo: show typed characters before the host confirms them. adaptive = only on a slow connection."),
            ]),
            Table(header: "[new_hosts]", path: ["new_hosts"],
                  summary: "What a host added in the app (Add host) starts with; chosen at the first launch and in Settings › New hosts. Every key is optional: a missing one, or one that names nothing in the file, gives the default shown. Existing [[profiles]] never change with it.",
                  fields: [
                    Field("startup_command", "string", default: quoted(Profile.defaultStartupCommand(id: "<id>")),
                          "\"\" = plain shell; any other text is run as it is (no <id> substitution)."),
                    Field("keybar", "string", default: quoted(profile.keyBar), "A [[keybars]] id."),
                    Field("gestures", "string", default: quoted(profile.gestures), "A [[gesture_maps]] id."),
                    Field("theme", "string", default: quoted(profile.theme), "A [[themes]] id."),
                    Field("menu", "string", default: quoted(Presets.defaultMenuID), "A [[menus]] id."),
                    Field("scroll", "table", default: "defaults",
                          "[new_hosts.scroll]: the same keys as [profiles.scroll]."),
                  ]),
            Table(header: "[new_hosts.scroll]", path: ["new_hosts", "scroll"], summary: "As [profiles.scroll].", fields: [
                Field("mode", "string", allowed: values(ScrollMode.self), default: quoted(profile.scroll.mode.rawValue)),
                Field("pixels_per_step", "number", default: TOMLEmitter.float(profile.scroll.pixelsPerStep)),
                Field("acceleration", "number", default: TOMLEmitter.float(profile.scroll.acceleration)),
                Field("up", "action", default: "none", "Required when mode = \"keys\"."),
                Field("down", "action", default: "none", "Required when mode = \"keys\"."),
            ]),
            Table(header: "[[keybars]]", path: ["keybars"], summary: "One key bar.", fields: [
                Field("id", "string", default: "required", idRule),
                Field("name", "string", default: "the id"),
                Field("pages", "array of tables", default: "none", "[[keybars.pages]]"),
            ]),
            Table(header: "[[keybars.pages]]", path: ["keybars", "pages"], summary: "One page of buttons.", fields: [
                Field("name", "string", default: "none"),
                Field("buttons", "array of inline tables", default: "none",
                      "Each: { label = \"…\", action = …, symbol = \"…\" }."),
            ]),
            Table(header: "button (inline, in buttons = [ … ])", path: ["keybars", "pages", "buttons"],
                  summary: "One key bar button.", fields: [
                Field("label", "string", default: "required", "Short text on the button; must not be empty."),
                Field("action", "action", default: "required", "Any action; \"dpad\" is allowed only here."),
                Field("symbol", "string", default: "none",
                      "SF Symbol name drawn instead of the label, e.g. \"mic\", \"doc.on.clipboard\"."),
            ]),
            Table(header: "[[menus]]", path: ["menus"],
                  summary: "One terminal menu: what the ⋯ button of the terminal screen shows, and where the button is.",
                  fields: [
                    Field("id", "string", default: "required", idRule + ". Hosts without `menu` use the id \"\(Presets.defaultMenuID)\""),
                    Field("name", "string", default: "the id"),
                    Field("items", "array of menu items", default: "none",
                          "In order. Each is a built-in name (a string, see \"Menu items\") or an inline table."),
                    Field("button_position", "string", allowed: values(MenuButtonPosition.self),
                          default: quoted(defaultMenu.buttonPosition.rawValue),
                          "hidden needs an \"open_menu\" action on the host's key bar or gesture map; without one the button is shown anyway (a warning)."),
                    Field("button_opacity", "number", default: TOMLEmitter.float(defaultMenu.buttonOpacity),
                          "\(TOMLEmitter.float(TerminalMenu.buttonOpacityRange.lowerBound))-\(TOMLEmitter.float(TerminalMenu.buttonOpacityRange.upperBound)); the button is fully opaque while the menu is open."),
                    Field("button_style", "string", allowed: values(MenuButtonStyle.self),
                          default: quoted(defaultMenu.buttonStyle.rawValue), "minimal = only the three dots, smaller."),
                  ]),
            Table(header: "menu item (inline table, in items = [ … ])", path: ["menus", "items"],
                  summary: "An entry of your own: { label, action } runs an action; { label, items } is a submenu. ({ builtin = \"name\" } is the long form of a built-in name.)",
                  fields: [
                    Field("label", "string", default: "required", "The entry's text; must not be empty."),
                    Field("symbol", "string", default: "none", "SF Symbol name shown next to the label, e.g. \"terminal\"."),
                    Field("action", "action", default: "required for an entry",
                          "Any action except \"dpad\", { modifier = … } and \"open_menu\"."),
                    Field("items", "array of menu items", default: "required for a submenu",
                          "Built-in names and { label, action } entries. No submenu inside a submenu."),
                  ]),
            Table(header: "submenu item (inline table, in a submenu's items = [ … ])", path: ["menus", "items", "items"],
                  summary: "As a menu item, without `items`.",
                  fields: [
                    Field("label", "string", default: "required"),
                    Field("symbol", "string", default: "none"),
                    Field("action", "action", default: "required"),
                  ]),
            Table(header: "[[gesture_maps]]", path: ["gesture_maps"], summary: "One gesture map; a gesture without a key does nothing extra.",
                  fields: [
                    Field("id", "string", default: "required", idRule),
                    Field("name", "string", default: "the id"),
                  ] + Gesture.allCases.map { Field($0.rawValue, "action", default: "none") }),
            Table(header: "[[themes]]", path: ["themes"], summary: "Font and colours. Colours are \"#rrggbb\".", fields: [
                Field("id", "string", default: "required", idRule),
                Field("name", "string", default: "the id"),
                Field("font_family", "string", allowed: FontCatalog.familyNames, default: quoted(theme.fontFamily),
                      "Another name is used if iOS has that font (with a warning)."),
                Field("font_size", "number", default: TOMLEmitter.float(theme.fontSize),
                      "\(TOMLEmitter.float(Theme.fontSizeRange.lowerBound))-\(TOMLEmitter.float(Theme.fontSizeRange.upperBound))."),
                Field("foreground", "string", default: "required", "#rrggbb"),
                Field("background", "string", default: "required", "#rrggbb"),
                Field("cursor", "string", default: "the foreground", "#rrggbb"),
                Field("selection", "string", default: "none (automatic)", "#rrggbb"),
                Field("palette", "array of 16 strings", default: "required",
                      "black, red, green, yellow, blue, magenta, cyan, white, then the 8 bright ones."),
            ]),
        ]
    }()

    /// The keys an action's inline table may have.
    public static let actionKeys = ["key", "ctrl", "alt", "shift", "text", "enter", "sequence", "delay_ms", "modifier",
                                    "switch_session", "zellij"]

    /// Every way to write an action.
    public static let actionForms: [(form: String, meaning: String)] = [
        ("{ key = \"esc\" }", "One key. Add ctrl = true, alt = true, shift = true for modifiers: { key = \"c\", ctrl = true }."),
        ("{ text = \"git status\", enter = true }", "Types the text; enter = true presses Enter after it (default false)."),
        ("[ action, action, … ]", "A sequence of key/text actions, sent in order."),
        ("{ sequence = [ … ], delay_ms = 50 }", "A sequence with a pause between steps (0-5000 ms)."),
        ("{ modifier = \"ctrl\" }", "Sticky modifier (\(StickyModifier.allowedValues.joined(separator: " | "))): tap = one-shot, double tap = lock."),
        ("{ zellij = \"tab_next\" }", "A name from [zellij_actions]."),
        ("{ switch_session = \"next\" }", "\"next\", \"prev\", or a number from 1 (position in the session list)."),
    ] + Action.unitNames.map { name, kind in
        ("\"\(name)\"", Action(kind).summary
            + (kind == .dpad ? ": key bar buttons only."
                : kind == .openMenu ? ": opens the terminal's menu; for key bar buttons and gestures (needed when a menu's button is hidden)."
                : "."))
    }

    /// The built-in menu items: name, what it does, when it shows.
    public static let menuBuiltins: [(name: String, meaning: String)] = MenuBuiltin.allCases.map {
        ($0.rawValue, "\($0.explanation) Shown: \($0.availability).")
    }

    /// The items of the built-in default menu, as they are written in `items = [ … ]`.
    public static var defaultMenuItems: String {
        Presets.defaultMenu.items.map { quoted(builtinName($0)) }.joined(separator: ", ")
    }

    private static func builtinName(_ item: MenuItem) -> String {
        if case .builtin(let builtin) = item.kind { return builtin.rawValue }
        return ""
    }

    public static var keyNames: String {
        "a single character (\"t\", \":\", \"/\") or one of: " + KeyChord.namedKeys.joined(separator: " ")
    }

    /// The whole reference as plain text.
    public static var reference: String {
        var out: [String] = [
            "Moshammer config.toml, schema version \(Configuration.schemaVersion)",
            "",
            "Rules: ids use \(idRule). Unknown keys are kept and reported as warnings.",
            "Comments are dropped when the app saves the file. No secrets belong in this file.",
        ]
        for table in tables {
            out.append("")
            out.append("\(table.header)  \(table.summary)")
            for f in table.fields {
                var line = "  \(f.name): \(f.type)"
                if !f.allowed.isEmpty { line += " (\(f.allowed.joined(separator: " | ")))" }
                line += ", default \(f.defaultValue)"
                if !f.notes.isEmpty { line += ". \(f.notes)" }
                out.append(line)
            }
        }
        out.append("")
        out.append("Actions (key bar buttons, gestures, menu entries, scroll up/down, [zellij_actions])")
        for (form, meaning) in actionForms { out.append("  \(form)  \(meaning)") }
        out.append("")
        out.append("Menu items (items = [ … ] of [[menus]]): built-in names, written as plain strings")
        for (name, meaning) in menuBuiltins { out.append("  \"\(name)\"  \(meaning)") }
        out.append("  The built-in default menu is: items = [\(defaultMenuItems)]")
        out.append("")
        out.append("Key names: \(keyNames)")
        return out.joined(separator: "\n") + "\n"
    }
}
