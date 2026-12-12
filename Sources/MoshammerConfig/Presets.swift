/// Built-in defaults. `defaultConfiguration` is what a fresh install writes; its TOML form is the
/// golden fixture `Tests/MoshammerConfigTests/Fixtures/default-config.toml`.
public enum Presets {
    public static let claudeZellijKeyBarID = "claude-zellij"
    public static let defaultGestureMapID = "default"
    public static let defaultThemeID = "dracula"

    // MARK: Zellij

    /// The Zellij version whose default keybindings `zellijActions` follows.
    public static let zellijVersionChecked = "0.45.1"

    /// Zellij's default keybindings (`zellij-utils/assets/config/default.kdl` at v0.45.1):
    /// - Ctrl t enters tab mode; in tab mode h/l are GoToPreviousTab/GoToNextTab and Ctrl t
    ///   returns to normal mode. We leave with Ctrl t rather than Esc or Enter: a lone ESC at the
    ///   end of a write is ambiguous to input parsers, and Enter would run a command if Zellij is
    ///   not running.
    /// - n in tab mode is NewTab and returns to normal mode.
    /// - Ctrl s toggles scroll mode; in scroll mode PageUp/PageDown page the scrollback.
    public static let zellijActions: [String: Action] = [
        "tab_prev": .sequence([.key("t", ctrl: true), .key("h"), .key("t", ctrl: true)]),
        "tab_next": .sequence([.key("t", ctrl: true), .key("l"), .key("t", ctrl: true)]),
        "new_tab": .sequence([.key("t", ctrl: true), .key("n")]),
        "scroll_mode": .key("s", ctrl: true),
        "scroll_page_up": .key("page_up"),
        "scroll_page_down": .key("page_down"),
    ]

    // MARK: Key bar

    /// "Claude Code + Zellij" (PLAN M3).
    public static let claudeZellijKeyBar = KeyBar(
        id: claudeZellijKeyBarID,
        name: "Claude Code + Zellij",
        pages: [
            KeyBarPage(name: "Main", buttons: [
                KeyBarButton("Esc", .key("esc")),
                KeyBarButton("Tab", .key("tab")),
                KeyBarButton("Ctrl", .modifier(.ctrl)),
                KeyBarButton("Alt", .modifier(.alt)),
                KeyBarButton(":", .key(":")),
                KeyBarButton("/", .key("/")),
                // One button for the four arrows: it opens a pad above the bar.
                KeyBarButton("Arrows", .dpad, symbol: "dpad"),
                KeyBarButton("/clear⏎", .text("/clear", enter: true)),
                KeyBarButton("◀ Tab", .zellij("tab_prev")),
                KeyBarButton("Tab ▶", .zellij("tab_next")),
                KeyBarButton("Paste", .paste, symbol: "doc.on.clipboard"),
                KeyBarButton("Mic", .voice, symbol: "mic"),
            ]),
            KeyBarPage(name: "Zellij", buttons: [
                KeyBarButton("Scroll", .zellij("scroll_mode")),
                KeyBarButton("PgUp", .zellij("scroll_page_up")),
                KeyBarButton("PgDn", .zellij("scroll_page_down")),
                KeyBarButton("New tab", .zellij("new_tab")),
                KeyBarButton("Sessions", .openSessionPicker),
                KeyBarButton("^C", .key("c", ctrl: true)),
                KeyBarButton("DE/EN", .voiceLanguageToggle),
            ]),
        ]
    )

    // MARK: Gestures

    /// Horizontal swipe = Zellij previous/next tab; two-finger swipe = switch live connection (PLAN M4).
    public static let defaultGestureMap = GestureMap(
        id: defaultGestureMapID,
        name: "Default",
        actions: [
            .swipeLeft: .zellij("tab_next"),
            .swipeRight: .zellij("tab_prev"),
            .twoFingerSwipeLeft: .switchSession(.next),
            .twoFingerSwipeRight: .switchSession(.previous),
        ]
    )

    // MARK: Scrolling

    /// Scroll settings offered by the settings UI. Each profile copies one; there is no reference.
    public static let scrollPresets: [(id: String, name: String, settings: ScrollSettings)] = [
        ("wheel", "Mouse wheel (Zellij, Neovim, less)", ScrollSettings(mode: .wheel)),
        ("arrows", "Arrow keys", ScrollSettings(mode: .keys, up: .key("up"), down: .key("down"))),
        ("pages", "Page Up / Page Down", ScrollSettings(mode: .keys, pixelsPerStep: 80, up: .key("page_up"), down: .key("page_down"))),
        // Not a Zellij default (Alt+↑/↓ is MoveFocus in 0.45.1): for a Zellij config that binds
        // "Alt Up"/"Alt Down" to ScrollUp/ScrollDown.
        ("alt-arrows", "Alt+↑ / Alt+↓", ScrollSettings(mode: .keys, up: .key("up", alt: true), down: .key("down", alt: true))),
        ("scrollback", "Local scrollback (SSH only)", ScrollSettings(mode: .scrollback)),
    ]

    // MARK: Themes

    /// Dracula (MIT), official terminal palette.
    public static let dracula = Theme(
        id: "dracula", name: "Dracula",
        foreground: "#f8f8f2", background: "#282a36", cursor: "#f8f8f2",
        palette: [
            "#21222c", "#ff5555", "#50fa7b", "#f1fa8c", "#bd93f9", "#ff79c6", "#8be9fd", "#f8f8f2",
            "#6272a4", "#ff6e6e", "#69ff94", "#ffffa5", "#d6acff", "#ff92df", "#a4ffff", "#ffffff",
        ]
    )

    /// Solarized (MIT), standard 16-colour terminal mapping.
    private static let solarizedPalette = [
        "#073642", "#dc322f", "#859900", "#b58900", "#268bd2", "#d33682", "#2aa198", "#eee8d5",
        "#002b36", "#cb4b16", "#586e75", "#657b83", "#839496", "#6c71c4", "#93a1a1", "#fdf6e3",
    ]

    public static let solarizedDark = Theme(
        id: "solarized-dark", name: "Solarized Dark",
        foreground: "#839496", background: "#002b36", cursor: "#93a1a1", palette: solarizedPalette
    )

    public static let solarizedLight = Theme(
        id: "solarized-light", name: "Solarized Light",
        foreground: "#657b83", background: "#fdf6e3", cursor: "#586e75", palette: solarizedPalette
    )

    /// The themes of a fresh install.
    public static let themes = [dracula, solarizedDark, solarizedLight]

    /// Gruvbox by Pavel Pertsev (morhetz/gruvbox, MIT): the dark, medium-contrast terminal palette.
    public static let gruvboxDark = Theme(
        id: "gruvbox-dark", name: "Gruvbox Dark",
        foreground: "#ebdbb2", background: "#282828", cursor: "#ebdbb2",
        palette: [
            "#282828", "#cc241d", "#98971a", "#d79921", "#458588", "#b16286", "#689d6a", "#a89984",
            "#928374", "#fb4934", "#b8bb26", "#fabd2f", "#83a598", "#d3869b", "#8ec07c", "#ebdbb2",
        ]
    )

    /// Nord by Arctic Ice Studio and Sven Greb (nordtheme/nord, MIT): the terminal mapping of
    /// its 16 colours (nord0–nord15).
    public static let nord = Theme(
        id: "nord", name: "Nord",
        foreground: "#d8dee9", background: "#2e3440", cursor: "#d8dee9",
        palette: [
            "#3b4252", "#bf616a", "#a3be8c", "#ebcb8b", "#81a1c1", "#b48ead", "#88c0d0", "#e5e9f0",
            "#4c566a", "#bf616a", "#a3be8c", "#ebcb8b", "#81a1c1", "#b48ead", "#8fbcbb", "#eceff4",
        ]
    )

    /// Tokyo Night by enkia (enkia/tokyo-night-vscode-theme, MIT), "Night" variant, with the
    /// terminal mapping used by folke/tokyonight.nvim (Apache-2.0).
    public static let tokyoNight = Theme(
        id: "tokyo-night", name: "Tokyo Night",
        foreground: "#c0caf5", background: "#1a1b26", cursor: "#c0caf5",
        palette: [
            "#15161e", "#f7768e", "#9ece6a", "#e0af68", "#7aa2f7", "#bb9af7", "#7dcfff", "#a9b1d6",
            "#414868", "#f7768e", "#9ece6a", "#e0af68", "#7aa2f7", "#bb9af7", "#7dcfff", "#c0caf5",
        ]
    )

    /// Catppuccin (catppuccin/catppuccin, MIT), "Mocha" flavour, terminal mapping from its
    /// style guide.
    public static let catppuccinMocha = Theme(
        id: "catppuccin-mocha", name: "Catppuccin Mocha",
        foreground: "#cdd6f4", background: "#1e1e2e", cursor: "#f5e0dc",
        palette: [
            "#45475a", "#f38ba8", "#a6e3a1", "#f9e2af", "#89b4fa", "#f5c2e7", "#94e2d5", "#bac2de",
            "#585b70", "#f38ba8", "#a6e3a1", "#f9e2af", "#89b4fa", "#f5c2e7", "#94e2d5", "#a6adc8",
        ]
    )

    /// Catppuccin (MIT), "Latte" flavour: the light one.
    public static let catppuccinLatte = Theme(
        id: "catppuccin-latte", name: "Catppuccin Latte",
        foreground: "#4c4f69", background: "#eff1f5", cursor: "#dc8a78",
        palette: [
            "#5c5f77", "#d20f39", "#40a02b", "#df8e1d", "#1e66f5", "#ea76cb", "#179299", "#acb0be",
            "#6c6f85", "#d20f39", "#40a02b", "#df8e1d", "#1e66f5", "#ea76cb", "#179299", "#bcc0cc",
        ]
    )

    /// Everything "New from preset" offers in the theme list: the fresh-install themes and
    /// more well-known palettes.
    public static let themePresets =
        themes + [gruvboxDark, nord, tokyoNight, catppuccinMocha, catppuccinLatte]

    // MARK: More key bars and gesture maps ("New from preset")

    /// A key bar without Zellij: for plain shells and other multiplexers.
    public static let plainShellKeyBar = KeyBar(
        id: "plain-shell",
        name: "Plain shell",
        pages: [
            KeyBarPage(name: "Main", buttons: [
                KeyBarButton("Esc", .key("esc")),
                KeyBarButton("Tab", .key("tab")),
                KeyBarButton("Ctrl", .modifier(.ctrl)),
                KeyBarButton("Alt", .modifier(.alt)),
                KeyBarButton("←", .key("left")),
                KeyBarButton("↑", .key("up")),
                KeyBarButton("↓", .key("down")),
                KeyBarButton("→", .key("right")),
                KeyBarButton("~", .key("~")),
                KeyBarButton("/", .key("/")),
                KeyBarButton("-", .key("-")),
                KeyBarButton("|", .key("|")),
                KeyBarButton("Paste", .paste, symbol: "doc.on.clipboard"),
            ]),
            KeyBarPage(name: "More", buttons: [
                KeyBarButton("Home", .key("home")),
                KeyBarButton("End", .key("end")),
                KeyBarButton("PgUp", .key("page_up")),
                KeyBarButton("PgDn", .key("page_down")),
                KeyBarButton("^C", .key("c", ctrl: true)),
                KeyBarButton("^D", .key("d", ctrl: true)),
                KeyBarButton("^Z", .key("z", ctrl: true)),
                KeyBarButton("^R", .key("r", ctrl: true)),
                KeyBarButton("Sessions", .openSessionPicker),
                KeyBarButton("Mic", .voice, symbol: "mic"),
            ]),
        ]
    )

    public static let keyBarPresets = [claudeZellijKeyBar, plainShellKeyBar]

    /// Only the two-finger session switch; one-finger swipes do nothing.
    public static let sessionsOnlyGestureMap = GestureMap(
        id: "sessions-only",
        name: "Sessions only",
        actions: [
            .twoFingerSwipeLeft: .switchSession(.next),
            .twoFingerSwipeRight: .switchSession(.previous),
        ]
    )

    public static let gestureMapPresets = [defaultGestureMap, sessionsOnlyGestureMap]

    // MARK: Terminal menus

    public static let defaultMenuID = "default"

    /// The terminal's ⋯ menu as it was before menus could be configured (ADR 0018): the same
    /// items in the same order. Used by every profile without a `menu`, unless the file has
    /// a `[[menus]]` entry with the id `default`.
    public static let defaultMenu = TerminalMenu(
        id: defaultMenuID,
        name: "Default",
        items: [
            .builtin(.sessions), .builtin(.sessionList), .builtin(.hosts), .divider,
            .builtin(.selectText), .divider,
            .builtin(.debugHUD), .builtin(.scrollMode), .divider,
            .builtin(.appearance), .builtin(.textLarger), .builtin(.textSmaller), .builtin(.saveSizeToTheme), .divider,
            .builtin(.reconnect), .builtin(.retryMosh), .builtin(.closeSession),
        ]
    )

    /// A shorter menu with the view settings in a submenu, a paste and a keyboard entry, and
    /// the small button.
    public static let compactMenu = TerminalMenu(
        id: "compact",
        name: "Compact",
        items: [
            .builtin(.sessions), .builtin(.sessionList), .builtin(.hosts), .divider,
            .builtin(.selectText), .builtin(.paste), .builtin(.keyboardToggle), .divider,
            .submenu("View", symbol: "textformat.size", [
                .builtin(.scrollMode), .builtin(.appearance), .builtin(.textLarger), .builtin(.textSmaller),
                .builtin(.saveSizeToTheme), .builtin(.debugHUD),
            ]),
            .divider,
            .builtin(.reconnect), .builtin(.retryMosh), .builtin(.closeSession),
        ],
        buttonStyle: .minimal
    )

    public static let menuPresets = [defaultMenu, compactMenu]

    // MARK: Whole config

    /// A fresh install: presets, no profiles yet. Both key bars and both gesture maps, so a
    /// host can switch between Zellij and a plain shell without a detour through Settings
    /// (ADR 0029). The first launch's setup then fills `[new_hosts]` (`HostSetup`).
    public static let defaultConfiguration = Configuration(
        app: AppSettings(),
        profiles: [],
        keyBars: keyBarPresets,
        gestureMaps: gestureMapPresets,
        themes: themes,
        menus: [defaultMenu],
        zellijActions: zellijActions
    )
}
