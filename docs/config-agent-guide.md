# Moshammer config: guide for coding agents

This is the text the app copies with **Settings › Config sync › Copy agent instructions**
(there with the path the user configured). It is generated from
`Sources/MoshammerConfig/ConfigAgentInstructions.swift` and `ConfigSchema.swift`; do not
edit it by hand (`MOSHAMMER_UPDATE_GOLDEN=1 swift test --filter MoshammerConfigTests`
rewrites it). Background: `docs/decisions/0017-config-backup-and-sync.md`; the prose
reference for people is `docs/config.md`.

```text
Instructions for editing a Moshammer config file

Moshammer is an iPhone SSH/Mosh terminal app. Its whole configuration (hosts, key bars,
gesture maps, terminal menus, themes, app settings) is one plain TOML file. The owner's iPhone keeps a
copy of it on this host so that you can edit it:

  ~/.config/moshammer/config.toml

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
  are written as TOML escapes: ESC is "\u001b", Tab "\t".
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

Reference

Moshammer config.toml, schema version 1

Rules: ids use letters, digits, - and _; unique in its list; other entries refer to it. Unknown keys are kept and reported as warnings.
Comments are dropped when the app saves the file. No secrets belong in this file.

(top level)  The whole file.
  schema_version: integer, default required. Currently 1. Never change it by hand.
  app: table, default defaults. App-wide settings.
  zellij_actions: table, default none. Named Zellij key bindings.
  profiles: array of tables, default none. Hosts: [[profiles]].
  keybars: array of tables, default none. Key bars: [[keybars]].
  gesture_maps: array of tables, default none. Gesture maps: [[gesture_maps]].
  themes: array of tables, default none. Fonts and colours: [[themes]].
  menus: array of tables, default none (the built-in default menu). Terminal menus: [[menus]].
  new_hosts: table, default none. What a host added in the app starts with: [new_hosts].

[app]  App-wide settings.
  lock_timeout_seconds: integer, default 60. Face ID again after this long in the background; 0 = always; must be >= 0.
  lock_enabled: boolean, default true. false turns the app lock off.
  link_open_mode: string (in_app | system | copy), default "in_app". What a tap on a link does.
  default_profile: string, default none. A profile id.
  keybar_haptics: boolean, default true. A light tap for every key bar press.
  output_fps: integer, default 30. The most frames a second in which remote output is drawn; 10 to 120, 120 = no limit. Lower saves battery; typing and local scrolling are not limited.
  voice_defaults_v2: boolean, default true (written by the app). A marker, not a setting. Keep it as it is.
  walking_mode: boolean, default false. Offers walking mode: what Claude Code says in Zellij panes is read aloud and answered by voice (ADR 0023, 0024).
  walking_read_back: boolean, default false. In walking mode, repeats a spoken message before it is sent; "cancel" or the headphone button drops it.
  walking_speech_rate: number, default 1. How fast walking mode speaks, as a multiple of the normal pace; 0.5 to 2.
  walking_talk_over: string (headphones | always | off), default "headphones". In walking mode, saying "stop" while an agent is read out ends that turn, like the headphone button, and the microphone opens for your reply. "headphones": only with headphones (on the speaker the microphone hears the read-out itself).
  walking_voices: table, default none. Voices for walking mode: [app.walking_voices].

[app.walking_voices]  "<zellij session>/<tab name>" = "<voice identifier>", or "<zellij session>" = "<voice identifier>" for a whole session. In walking mode, the voice that reads a Zellij tab's or session's agents. A tab's entry wins over its session's. Voices are chosen on the walking mode start screen.

[zellij_actions]  name = action. Names follow the id rule. Only key, text and sequence actions. Referred to as { zellij = "name" }.

[[profiles]]  One host.
  id: string, default required. Stable id (letters, digits, - and _; unique in its list; other entries refer to it). Do not change the id of an existing host: its saved password and open sessions go by it.
  name: string, default the id. Display name.
  host: string, default required. Host name or address.
  port: integer, default 22. 1-65535.
  user: string, default required
  transport: string (ssh | mosh), default "ssh"
  ssh_key: string, default none. Id of a key in the app's key store. Omit for password sign-in. Never a key file or key text.
  startup_command: string, default "zellij attach -c <id>". Run after login. "" = plain shell.
  keybar: string, default "claude-zellij". A [[keybars]] id.
  gestures: string, default "default". A [[gesture_maps]] id.
  theme: string, default "dracula". A [[themes]] id.
  menu: string, default "default". A [[menus]] id: the terminal's ⋯ menu. Without a [[menus]] entry with the id "default" the built-in default menu is used.
  clipboard_osc52: string (allow | ask | deny), default "ask". May a remote program set the iPhone clipboard.
  paste_confirm_multiline: boolean, default true. Ask before pasting text with line breaks.
  scroll: table, default defaults. [profiles.scroll]
  voice: table, default defaults. [profiles.voice]
  mosh: table, default defaults. [profiles.mosh]

[profiles.scroll]  How a vertical drag scrolls.
  mode: string (wheel | keys | scrollback), default "wheel". wheel = mouse-wheel events (right for Zellij); keys = send up/down; scrollback = local, SSH only.
  pixels_per_step: number, default 20.0. > 0.
  acceleration: number, default 1.0. > 0.
  up: action, default none. Required when mode = "keys".
  down: action, default none. Required when mode = "keys".

[profiles.voice]  Voice input.
  language: string (de | en), default "en"
  mode: string (review | auto_send | auto_send_enter), default "auto_send". What happens with the text when a dictation ends.
  activation: string (toggle | push_to_talk), default "toggle"

[profiles.mosh]  Only used with transport = "mosh".
  server_command: string, default none (mosh-server). Replaces mosh-server, e.g. a full path.
  udp_port_range: array of 2 integers, default none. [first, last], e.g. [60001, 60010].
  locale: string, default "en_US.UTF-8". Passed as LANG.
  prediction: string (adaptive | always | never), default "adaptive". Local echo: show typed characters before the host confirms them. adaptive = only on a slow connection.

[new_hosts]  What a host added in the app (Add host) starts with; chosen at the first launch and in Settings › New hosts. Every key is optional: a missing one, or one that names nothing in the file, gives the default shown. Existing [[profiles]] never change with it.
  startup_command: string, default "zellij attach -c <id>". "" = plain shell; any other text is run as it is (no <id> substitution).
  keybar: string, default "claude-zellij". A [[keybars]] id.
  gestures: string, default "default". A [[gesture_maps]] id.
  theme: string, default "dracula". A [[themes]] id.
  menu: string, default "default". A [[menus]] id.
  scroll: table, default defaults. [new_hosts.scroll]: the same keys as [profiles.scroll].

[new_hosts.scroll]  As [profiles.scroll].
  mode: string (wheel | keys | scrollback), default "wheel"
  pixels_per_step: number, default 20.0
  acceleration: number, default 1.0
  up: action, default none. Required when mode = "keys".
  down: action, default none. Required when mode = "keys".

[[keybars]]  One key bar.
  id: string, default required. letters, digits, - and _; unique in its list; other entries refer to it
  name: string, default the id
  pages: array of tables, default none. [[keybars.pages]]

[[keybars.pages]]  One page of buttons.
  name: string, default none
  buttons: array of inline tables, default none. Each: { label = "…", action = …, symbol = "…" }.

button (inline, in buttons = [ … ])  One key bar button.
  label: string, default required. Short text on the button; must not be empty.
  action: action, default required. Any action; "dpad" is allowed only here.
  symbol: string, default none. SF Symbol name drawn instead of the label, e.g. "mic", "doc.on.clipboard".

[[menus]]  One terminal menu: what the ⋯ button of the terminal screen shows, and where the button is.
  id: string, default required. letters, digits, - and _; unique in its list; other entries refer to it. Hosts without `menu` use the id "default"
  name: string, default the id
  items: array of menu items, default none. In order. Each is a built-in name (a string, see "Menu items") or an inline table.
  button_position: string (top_right | top_left | bottom_right | bottom_left | hidden), default "top_right". hidden needs an "open_menu" action on the host's key bar or gesture map; without one the button is shown anyway (a warning).
  button_opacity: number, default 0.45. 0.2-1.0; the button is fully opaque while the menu is open.
  button_style: string (floating | minimal), default "floating". minimal = only the three dots, smaller.

menu item (inline table, in items = [ … ])  An entry of your own: { label, action } runs an action; { label, items } is a submenu. ({ builtin = "name" } is the long form of a built-in name.)
  label: string, default required. The entry's text; must not be empty.
  symbol: string, default none. SF Symbol name shown next to the label, e.g. "terminal".
  action: action, default required for an entry. Any action except "dpad", { modifier = … } and "open_menu".
  items: array of menu items, default required for a submenu. Built-in names and { label, action } entries. No submenu inside a submenu.

submenu item (inline table, in a submenu's items = [ … ])  As a menu item, without `items`.
  label: string, default required
  symbol: string, default none
  action: action, default required

[[gesture_maps]]  One gesture map; a gesture without a key does nothing extra.
  id: string, default required. letters, digits, - and _; unique in its list; other entries refer to it
  name: string, default the id
  swipe_left: action, default none
  swipe_right: action, default none
  two_finger_swipe_left: action, default none
  two_finger_swipe_right: action, default none
  tap: action, default none
  double_tap: action, default none
  two_finger_tap: action, default none
  long_press: action, default none

[[themes]]  Font and colours. Colours are "#rrggbb".
  id: string, default required. letters, digits, - and _; unique in its list; other entries refer to it
  name: string, default the id
  font_family: string (JetBrains Mono | IBM Plex Mono | Source Code Pro | Menlo | system), default "Menlo". Another name is used if iOS has that font (with a warning).
  font_size: number, default 13.0. 6.0-48.0.
  foreground: string, default required. #rrggbb
  background: string, default required. #rrggbb
  cursor: string, default the foreground. #rrggbb
  selection: string, default none (automatic). #rrggbb
  palette: array of 16 strings, default required. black, red, green, yellow, blue, magenta, cyan, white, then the 8 bright ones.

Actions (key bar buttons, gestures, menu entries, scroll up/down, [zellij_actions])
  { key = "esc" }  One key. Add ctrl = true, alt = true, shift = true for modifiers: { key = "c", ctrl = true }.
  { text = "git status", enter = true }  Types the text; enter = true presses Enter after it (default false).
  [ action, action, … ]  A sequence of key/text actions, sent in order.
  { sequence = [ … ], delay_ms = 50 }  A sequence with a pause between steps (0-5000 ms).
  { modifier = "ctrl" }  Sticky modifier (ctrl | alt): tap = one-shot, double tap = lock.
  { zellij = "tab_next" }  A name from [zellij_actions].
  { switch_session = "next" }  "next", "prev", or a number from 1 (position in the session list).
  "paste"  Paste.
  "voice"  Voice input.
  "voice_language_toggle"  Toggle voice language.
  "open_session_picker"  Open session picker.
  "open_menu"  Open terminal menu: opens the terminal's menu; for key bar buttons and gestures (needed when a menu's button is hidden).
  "dpad"  Arrow pad (↑ ← ↓ →): key bar buttons only.

Menu items (items = [ … ] of [[menus]]): built-in names, written as plain strings
  "sessions"  Opens the session picker (live sessions, New session). Shown: always.
  "session_list"  One entry per other live session, to switch to it directly. Shown: one entry per other live session; nothing with a single session.
  "hosts"  Back to the host list; the sessions stay connected. Shown: always.
  "select_text"  The next drag selects text. Shown: always.
  "debug_hud"  Switch for the debug overlay (frame times, grid size). Shown: always.
  "scroll_mode"  Chooses how a vertical drag scrolls in this session. Shown: always.
  "appearance"  Opens the editor of the session's theme. Shown: always.
  "text_larger"  One step larger text in this session. Shown: always.
  "text_smaller"  One step smaller text in this session. Shown: always.
  "save_size_to_theme"  Writes this session's text size to its theme. Shown: only after the text size of this session was changed (pinch, larger/smaller text).
  "reconnect"  Connects again at once. Shown: only while the session is not connected.
  "retry_mosh"  Tries Mosh again for a session that fell back to SSH. Shown: only while a Mosh host runs over the SSH fallback.
  "close_session"  Ends this session. Shown: always.
  "keyboard_toggle"  Shows or hides the on-screen keyboard. Shown: always.
  "paste"  Pastes the clipboard into the terminal. Shown: always; disabled while the session is not connected.
  "config_sync_check"  Fetches and checks the config file on the sync host. Shown: only when config sync with a host is switched on.
  "divider"  A separator line between groups of items. Shown: between two groups that both show something.
  The built-in default menu is: items = ["sessions", "session_list", "hosts", "divider", "select_text", "divider", "debug_hud", "scroll_mode", "divider", "appearance", "text_larger", "text_smaller", "save_size_to_theme", "divider", "reconnect", "retry_mosh", "close_session"]

Key names: a single character ("t", ":", "/") or one of: esc tab enter backspace delete insert home end page_up page_down up down left right space f1 f2 f3 f4 f5 f6 f7 f8 f9 f10 f11 f12

Worked examples

1. Add a key bar button that types a command. Find the key bar (`[[keybars]]` with the
   right `id`), then the page (`[[keybars.pages]]`), and add one line to its
   `buttons = [ ... ]` list:
     { label = "gs", action = { text = "git status", enter = true } },
   A label should be short: the button is as wide as its label.

2. Add a host. Append after the last `[[profiles]]` entry (and its sub-tables):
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
     { label = "git status", symbol = "terminal", action = { text = "git status", enter = true } },
   If the file has no `[[menus]]` entry with that id yet, the host shows the built-in
   default menu. Add it as an entry of its own, with your line in it (top level, for
   example after the last `[[keybars]]` entry and its pages):
     [[menus]]
     id = "default"
     name = "Default"
     items = [
       "sessions", "session_list", "hosts", "divider",
       "select_text",
       { label = "git status", symbol = "terminal", action = { text = "git status", enter = true } },
       "divider",
       "debug_hud", "scroll_mode", "divider",
       "appearance", "text_larger", "text_smaller", "save_size_to_theme", "divider",
       "reconnect", "retry_mosh", "close_session",
     ]
   Keep the built-in names you do not want to remove; "divider" separates groups.

7. Change local echo of a Mosh host (typed characters appear before the host confirms
   them; by default only on slow connections). In that host's `[profiles.mosh]`
   table (add the table at the end of the host's entry if it has none):
     prediction = "never"
   or `"always"`; remove the line for the default, `"adaptive"`. It only matters
   with `transport = "mosh"`, and open sessions follow it at once.
```
