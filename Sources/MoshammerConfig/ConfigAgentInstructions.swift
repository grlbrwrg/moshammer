/// The text behind "Copy agent instructions" (Settings › Config sync), and the source of
/// docs/config-agent-guide.md (a golden test keeps the file equal to `guide`).
///
/// It is written for a coding agent on the user's host and has to be enough on its own:
/// the agent may have neither this repository nor any tool that knows the format. The
/// phone is the validator. The schema part is `ConfigSchema.reference`, so a new key
/// shows up here without anyone remembering to add it.
public enum ConfigAgentInstructions {
    /// Replaced by the configured remote path.
    public static let pathPlaceholder = "{{CONFIG_PATH}}"
    public static let defaultPath = "~/.config/moshammer/config.toml"

    /// The host example of the instructions; a test loads it.
    public static let hostExample = """
        [[profiles]]
        id = "buildbox"
        name = "Build box"
        host = "build.example.com"
        port = 22
        user = "alice"
        transport = "ssh"
        startup_command = "zellij attach -c buildbox"
        keybar = "claude-zellij"
        gestures = "default"
        theme = "dracula"
        """

    /// The key bar button example; a test loads it.
    public static let buttonExample = "{ label = \"gs\", action = { text = \"git status\", enter = true } },"

    /// The menu example: the built-in default menu with one entry added; a test loads it.
    public static let menuEntryExample = "{ label = \"git status\", symbol = \"terminal\", action = { text = \"git status\", enter = true } },"

    public static let menuExample = """
        [[menus]]
        id = "default"
        name = "Default"
        items = [
          "sessions", "session_list", "hosts", "divider",
          "select_text",
          \(menuEntryExample)
          "divider",
          "debug_hud", "scroll_mode", "divider",
          "appearance", "text_larger", "text_smaller", "save_size_to_theme", "divider",
          "reconnect", "retry_mosh", "close_session",
        ]
        """

    static let introduction = """
        Instructions for editing a Moshammer config file

        Moshammer is an iPhone SSH/Mosh terminal app. Its whole configuration (hosts, key bars,
        gesture maps, terminal menus, themes, app settings) is one plain TOML file. The owner's iPhone keeps a
        copy of it on this host so that you can edit it:

          \(pathPlaceholder)

        How a change reaches the phone
        1. Read the file. Read the reference below before you change anything.
        2. Make the smallest edit that does what was asked. Leave everything else as it is.
        3. Save the complete file to the same path (write it in one go; never leave a half
           written or temporary file at that path).
        4. Tell the user: "Open Moshammer, Settings › Config sync, and tap Check now." There is
           no validator on this host: the phone is the validator. Check now fetches the file
           and checks it on the spot. (The phone also looks by itself when the app is opened
           or brought back to the foreground.)
        5. The phone then shows one of two things:
           - "Valid": a summary of what you changed, for the user to review. Nothing is
             applied until they tap Apply. Changes to where the app connects or what it runs
             are marked as sensitive.
           - A list of problems, each as `path: message` (for example
             `profiles[1].port: 70000 is not a valid port; use 1–65535`; indices count from 0 in file
             order; TOML syntax errors come with line and column). Nothing is applied. The
             user copies the list back to you ("Copy issues"); fix exactly those, save, and
             ask them to tap Check now again.

        Rules
        - Keep `schema_version` as it is.
        - Ids (`id` of hosts, key bars, gesture maps, menus, themes; names in [zellij_actions]) use
          letters, digits, - and _ only, and are unique within their list. Never change the
          id of an existing entry: other entries, saved passwords and open sessions refer to
          it. A host's `keybar`, `gestures`, `theme` and `menu` must name ids that exist
          (`menu` may be left out: the host then shows the menu with the id "default").
        - No secrets in this file: no passwords, private keys, passphrases or tokens. `ssh_key`
          is only the id of a key in the phone's Keychain; you cannot create a key. For a new
          host leave `ssh_key` out (password sign-in) unless the user names an existing key id.
        - Keys you do not know are kept by the app and shown as warnings: do not remove them,
          and do not invent new ones.
        - Comments are allowed, but they are lost as soon as the app saves the file (after any
          change made on the phone). Do not rely on them.
        - Only make changes to host, port, user, transport, ssh_key, startup_command,
          clipboard_osc52, paste_confirm_multiline, the app lock or link_open_mode when the
          user asked for exactly that.
        - This file is the only thing that is synced. Do not create other files for the app.

        Common mistakes
        - A table where an array of tables is needed: hosts are `[[profiles]]`, key bars
          `[[keybars]]` with `[[keybars.pages]]`, also `[[gesture_maps]]`, `[[menus]]` and
          `[[themes]]` (double brackets). `[app]` and `[zellij_actions]` are single tables.
        - Appending a `[[keybars.pages]]` or `[profiles.scroll]` block at the end of the file:
          it then belongs to the last key bar or host above it, not the one you meant. Put
          sub-tables directly after the entry they belong to.
        - Putting a new key after a `[table]` header it does not belong to (top-level keys
          such as `schema_version` must come before the first table).
        - Buttons are inline tables inside `buttons = [ ... ]`: `{ label = "...", action = ... }`,
          separated by commas. An action needs exactly one of key, text, sequence, modifier,
          switch_session, zellij.
        - `{ text = "ls" }` only types; add `enter = true` to run it. Control characters in text
          are written as TOML escapes: ESC is "\\u001b", Tab "\\t".
        - Key names are lowercase words from the list below ("esc", not "Escape"; "enter", not
          "return"; "page_up", not "PageUp"). Ctrl+C is `{ key = "c", ctrl = true }`, not "ctrl+c".
        - "dpad" is only valid as the action of a key bar button.
        - The terminal's ⋯ menu is `[[menus]]`, not a key bar. Its `items` list mixes plain
          strings (built-in names such as "sessions"; only the names listed under "Menu items")
          and inline tables (`{ label = "...", action = ... }` or a submenu
          `{ label = "...", items = [ ... ] }`, written on one line). A menu entry cannot use
          "dpad", `{ modifier = ... }` or "open_menu", and a submenu cannot hold a submenu.
        - `button_position = "hidden"` needs a way to open the menu: put
          `{ label = "Menu", symbol = "ellipsis", action = "open_menu" }` on the host's key bar
          or e.g. `two_finger_tap = "open_menu"` in its gesture map. Without one the phone
          warns and keeps showing the button.
        - A [zellij_actions] entry may hold only key, text and sequence actions; a
          `{ zellij = "name" }` action must name an entry that exists.
        - Colours are "#rrggbb" (six hex digits, with the #). `palette` has exactly 16 entries.
        - `mode = "keys"` in [profiles.scroll] needs both `up` and `down`.
        - Numbers and booleans are not quoted: `port = 22`, `enter = true`.
        """

    static let examples = """
        Worked examples

        1. Add a key bar button that types a command. Find the key bar (`[[keybars]]` with the
           right `id`), then the page (`[[keybars.pages]]`), and add one line to its
           `buttons = [ ... ]` list:
             \(buttonExample)
           A label should be short: the button is as wide as its label.

        2. Add a host. Append after the last `[[profiles]]` entry (and its sub-tables):
        \(indented(hostExample, by: 5))
           `keybar`, `gestures` and `theme` must be ids that exist in the file. No `ssh_key`:
           the phone asks for the password (or the user picks a key in the app afterwards).
           The user will have to confirm the host's key on the phone at the first connection.

        3. Change a theme colour. In the `[[themes]]` entry with the right `id` change, for
           example, `background = "#1e1e2e"`. The 16 `palette` entries are, in order: black,
           red, green, yellow, blue, magenta, cyan, white, then the bright versions of each.

        4. Add a gesture. In the `[[gesture_maps]]` entry the host uses (its `gestures` id) add
           a line such as:
             double_tap = { key = "esc" }
           or `two_finger_tap = "open_session_picker"`, `long_press = "paste"`.

        5. Change voice settings of a host. In that host's `[profiles.voice]` table (directly
           after its `[[profiles]]` entry; add the table there if it is missing):
             [profiles.voice]
             language = "de"
             mode = "auto_send_enter"
             activation = "push_to_talk"

        6. Add a menu entry that types a command (the ⋯ menu of the terminal screen). Find the
           `[[menus]]` entry the host uses (its `menu` id; "default" when the host has no
           `menu` key) and add one line to its `items = [ ... ]` list, where it should appear:
             \(menuEntryExample)
           If the file has no `[[menus]]` entry with that id yet, the host shows the built-in
           default menu. Add it as an entry of its own, with your line in it (top level, for
           example after the last `[[keybars]]` entry and its pages):
        \(indented(menuExample, by: 5))
           Keep the built-in names you do not want to remove; "divider" separates groups.

        7. Change local echo of a Mosh host (typed characters appear before the host confirms
           them; by default only on slow connections). In that host's `[profiles.mosh]`
           table (add the table at the end of the host's entry if it has none):
             prediction = "never"
           or `"always"`; remove the line for the default, `"adaptive"`. It only matters
           with `transport = "mosh"`, and open sessions follow it at once.
        """

    private static func indented(_ text: String, by count: Int) -> String {
        let pad = String(repeating: " ", count: count)
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { pad + $0 }.joined(separator: "\n")
    }

    public static let template: String =
        introduction + "\n\nReference\n\n" + ConfigSchema.reference + "\n" + examples + "\n"

    /// The instructions for a file at `remotePath`.
    public static func text(remotePath: String) -> String {
        template.replacingOccurrences(of: pathPlaceholder, with: remotePath)
    }

    /// docs/config-agent-guide.md: the same text for the default path, as a Markdown file.
    public static var guide: String {
        """
        # Moshammer config: guide for coding agents

        This is the text the app copies with **Settings › Config sync › Copy agent instructions**
        (there with the path the user configured). It is generated from
        `Sources/MoshammerConfig/ConfigAgentInstructions.swift` and `ConfigSchema.swift`; do not
        edit it by hand (`MOSHAMMER_UPDATE_GOLDEN=1 swift test --filter MoshammerConfigTests`
        rewrites it). Background: `docs/decisions/0017-config-backup-and-sync.md`; the prose
        reference for people is `docs/config.md`.

        ```text
        \(text(remotePath: defaultPath))```

        """
    }
}
