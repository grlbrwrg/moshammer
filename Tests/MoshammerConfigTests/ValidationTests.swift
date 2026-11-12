import Foundation
import Testing
@testable import MoshammerConfig

@Suite struct ValidationTests {
    /// Loads the default config plus `extra` and returns the issues.
    func check(_ extra: String, knownKeyIDs: Set<String>? = nil) -> [ConfigIssue] {
        issues(defaultTOML(appending: extra), knownKeyIDs: knownKeyIDs)
    }

    func message(_ issues: [ConfigIssue], at path: String) -> String? {
        issues.first { $0.path == path && $0.severity == .error }?.message
    }

    static let profileHead = """
    [[profiles]]
    id = "a"
    host = "h"
    user = "u"

    """

    @Test func collectsAllProblemsAtOnce() {
        let found = check("""
        [[profiles]]
        id = "a"
        host = "h"
        user = "u"
        port = 70000
        transport = "telnet"
        keybar = "nope"
        theme = "missing"

        [[profiles]]
        id = "a"
        user = "u"
        port = 0
        """)
        #expect(errorPaths(found) == [
            "profiles[0].transport", "profiles[1].host", "profiles[1].id", "profiles[0].port",
            "profiles[0].keybar", "profiles[0].theme", "profiles[1].port",
        ])
        #expect(message(found, at: "profiles[0].port") == "70000 is not a valid port; use 1–65535")
        #expect(message(found, at: "profiles[0].transport") == "unknown value \"telnet\"; allowed: ssh, mosh")
        #expect(message(found, at: "profiles[1].id") == "duplicate profile id \"a\" (also used by profiles[0])")
        #expect(message(found, at: "profiles[0].keybar") == "refers to key bar \"nope\", which does not exist; available: claude-zellij")
        #expect(message(found, at: "profiles[1].host") == "is missing; every profile needs a host name or address")
    }

    @Test func errorDescriptionIsReadable() {
        let e = ConfigError.invalid(check(Self.profileHead + "port = 0\n"))
        #expect(e.description == """
            The config file has problems:
              error: profiles[0].port: 0 is not a valid port; use 1–65535
            """)
    }

    @Test func unknownEnumValuesListAllowedValues() {
        let found = check(Self.profileHead + """
        clipboard_osc52 = "sometimes"

        [profiles.scroll]
        mode = "smooth"

        [profiles.voice]
        language = "fr"
        mode = "shout"
        """)
        #expect(message(found, at: "profiles[0].clipboard_osc52") == "unknown value \"sometimes\"; allowed: allow, ask, deny")
        #expect(message(found, at: "profiles[0].scroll.mode") == "unknown value \"smooth\"; allowed: wheel, keys, scrollback")
        #expect(message(found, at: "profiles[0].voice.language") == "unknown value \"fr\"; allowed: de, en")
        #expect(message(found, at: "profiles[0].voice.mode") == "unknown value \"shout\"; allowed: review, auto_send, auto_send_enter")
    }

    @Test func appSettings() {
        let found = issues("""
        schema_version = 1
        [app]
        link_open_mode = "browser"
        default_profile = "ghost"
        lock_timeout_seconds = -1
        """)
        #expect(message(found, at: "app.link_open_mode") == "unknown value \"browser\"; allowed: in_app, system, copy")
        #expect(message(found, at: "app.default_profile") == "refers to profile \"ghost\", which does not exist")
        #expect(message(found, at: "app.lock_timeout_seconds") == "must be 0 or more seconds")
    }

    @Test func typeMismatches() {
        let found = check("""
        [[profiles]]
        id = "a"
        host = "h"
        user = "u"
        port = "22"
        paste_confirm_multiline = "yes"
        scroll = "wheel"
        """)
        #expect(message(found, at: "profiles[0].port") == "must be an integer, found string")
        #expect(message(found, at: "profiles[0].paste_confirm_multiline") == "must be true or false, found string")
        #expect(message(found, at: "profiles[0].scroll") == "must be a table, found string")
    }

    @Test func sshKeyReferencesAreCheckedWhenKeysAreKnown() {
        let text = Self.profileHead + "ssh_key = \"old-key\"\n"
        #expect(check(text).isEmpty)
        let found = check(text, knownKeyIDs: ["ed25519-main", "se-p256"])
        #expect(message(found, at: "profiles[0].ssh_key") ==
            "refers to key \"old-key\", which is not in the key store; available: ed25519-main, se-p256")
    }

    @Test func danglingGestureMapAndBadIDs() {
        let found = check("""
        [[profiles]]
        id = "has space"
        host = "h"
        user = "u"
        gestures = "swipy"

        [[keybars]]
        id = "claude-zellij"
        """)
        #expect(message(found, at: "profiles[0].id") == "\"has space\" is not a valid id; use letters, digits, - and _ only")
        #expect(message(found, at: "profiles[0].gestures") == "refers to gesture map \"swipy\", which does not exist; available: default")
        #expect(message(found, at: "keybars[1].id") == "duplicate key bar id \"claude-zellij\" (also used by keybars[0])")
    }

    @Test func scrollSettings() {
        let found = check(Self.profileHead + """
        transport = "mosh"

        [profiles.scroll]
        mode = "keys"
        pixels_per_step = 0
        acceleration = -1
        """)
        #expect(message(found, at: "profiles[0].scroll.up") == "is required when mode = \"keys\"")
        #expect(message(found, at: "profiles[0].scroll.down") == "is required when mode = \"keys\"")
        #expect(message(found, at: "profiles[0].scroll.pixels_per_step") == "must be greater than 0")
        #expect(message(found, at: "profiles[0].scroll.acceleration") == "must be greater than 0 (1.0 = no acceleration)")

        let mosh = try? ConfigCodec.decode(defaultTOML(appending: Self.profileHead + """
        transport = "mosh"
        [profiles.scroll]
        mode = "scrollback"
        """))
        #expect(mosh?.warnings.map(\.path) == ["profiles[0].scroll.mode"])
    }

    @Test func moshSettings() {
        let found = check(Self.profileHead + """
        [profiles.mosh]
        udp_port_range = [61000, 60000]
        server_command = ""
        locale = ""
        """)
        #expect(message(found, at: "profiles[0].mosh.udp_port_range") ==
            "[61000, 60000] is not a valid range; use [first, last] with 1 ≤ first ≤ last ≤ 65535")
        #expect(message(found, at: "profiles[0].mosh.server_command") == "must not be empty; remove it to use mosh-server")
        #expect(message(found, at: "profiles[0].mosh.locale") == "must not be empty, e.g. \"en_US.UTF-8\"")
        let shape = check(Self.profileHead + "[profiles.mosh]\nudp_port_range = [60000]\n")
        #expect(message(shape, at: "profiles[0].mosh.udp_port_range") == "must be two port numbers, e.g. [60001, 60010]")
    }

    @Test func themeColours() {
        let found = check("""
        [[themes]]
        id = "bad"
        font_size = 100
        foreground = "white"
        background = "#12345"
        cursor = "#gggggg"
        palette = ["#000000", "#00000", 3]
        """)
        #expect(message(found, at: "themes[3].foreground") == "\"white\" is not a colour; use #rrggbb, e.g. \"#1e1e2e\"")
        #expect(message(found, at: "themes[3].background") == "\"#12345\" is not a colour; use #rrggbb, e.g. \"#1e1e2e\"")
        #expect(message(found, at: "themes[3].cursor") == "\"#gggggg\" is not a colour; use #rrggbb, e.g. \"#1e1e2e\"")
        #expect(message(found, at: "themes[3].palette") == "has 3 colours; it needs exactly 16 (8 normal, then 8 bright)")
        #expect(message(found, at: "themes[3].palette[1]") == "\"#00000\" is not a colour; use #rrggbb, e.g. \"#1e1e2e\"")
        #expect(message(found, at: "themes[3].palette[2]") == "must be a colour string such as \"#cc0000\", found integer")
        #expect(message(found, at: "themes[3].font_size") == "100.0 is out of range; use 6–48")
        #expect(RGBColor(hex: "#1E1f2a") == RGBColor(red: 0x1e, green: 0x1f, blue: 0x2a))
    }

    @Test func actions() {
        let found = check("""
        [[keybars]]
        id = "bad"

        [[keybars.pages]]
        buttons = [
          { label = "", action = { key = "escape" } },
          { label = "a", action = { zellij = "tab_nxt" } },
          { label = "b", action = "pastee" },
          { label = "c", action = { key = "x", text = "y" } },
          { label = "d", action = { sequence = [] } },
          { label = "e", action = { switch_session = 0 } },
          { label = "f", action = { modifier = "shift" } },
          { label = "g", action = { sequence = [{ key = "a" }], delay_ms = 99999 } },
          { label = "h", action = { text = "" } },
          { label = "i", action = { switch_session = "first" } },
          { label = "j", action = 3 },
          { label = "k" },
          { label = "l", action = {} },
        ]
        """)
        let b = "keybars[1].pages[0].buttons"
        #expect(message(found, at: "\(b)[0].label") == "must not be empty")
        #expect(message(found, at: "\(b)[0].action.key")?.hasPrefix("unknown key \"escape\"; use a single character or one of: esc, tab,") == true)
        #expect(message(found, at: "\(b)[1].action.zellij")?.hasPrefix("unknown Zellij action \"tab_nxt\"; define it in [zellij_actions]; available: new_tab,") == true)
        #expect(message(found, at: "\(b)[2].action")?.hasPrefix("unknown action \"pastee\"; write one of \"paste\", \"voice\"") == true)
        #expect(message(found, at: "\(b)[3].action") == "action has more than one kind (key, text); use exactly one")
        #expect(message(found, at: "\(b)[4].action") == "sequence must contain at least one action")
        #expect(message(found, at: "\(b)[5].action.switch_session") == "session numbers start at 1")
        #expect(message(found, at: "\(b)[6].action.modifier") == "unknown value \"shift\"; allowed: ctrl, alt")
        #expect(message(found, at: "\(b)[7].action.delay_ms") == "must be between 0 and 5000")
        #expect(message(found, at: "\(b)[8].action.text") == "must not be empty (or set enter = true)")
        #expect(message(found, at: "\(b)[9].action.switch_session") == "must be \"next\", \"prev\" or a session number (1, 2, …)")
        #expect(message(found, at: "\(b)[10].action")?.hasPrefix("must be an action") == true)
        #expect(message(found, at: "\(b)[11].action") == "is missing; every button needs an action")
        #expect(message(found, at: "\(b)[12].action") == "action needs one of: key, text, sequence, modifier, switch_session, zellij")
    }

    @Test func zellijActionsMayOnlySendInput() {
        let text = defaultTOML().replacingOccurrences(of: "scroll_mode = { ctrl = true, key = \"s\" }",
                                                      with: "scroll_mode = [{ key = \"s\", ctrl = true }, \"paste\"]")
        let found = issues(text)
        #expect(message(found, at: "zellij_actions.scroll_mode") ==
            "may only contain keys, text and sequences (it is sent to Zellij as input)")
    }

    @Test func missingSchemaVersion() {
        #expect(issues("[app]\n") == [ConfigIssue(.error, path: "schema_version", "is missing; add `schema_version = 1` at the top of the file")])
        #expect(errorPaths(issues("schema_version = \"1\"\n")) == ["schema_version"])
    }

    @Test func validateIsUsableWithoutLoading() {
        var c = Presets.defaultConfiguration
        c.profiles.append(Profile(id: "x", name: "X", host: "", user: "u", theme: "nope"))
        #expect(errorPaths(c.validate()) == ["profiles[0].host", "profiles[0].theme"])
    }
}
