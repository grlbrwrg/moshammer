# Config file reference (schema v1)

Moshammer keeps all settings in one TOML file, `config.toml`. The settings UI reads and writes
the same file. Code: `Sources/MoshammerConfig`. Library choice: ADR 0004.

## How the file is handled

- **Load:** parse → raw document → migrate by `schema_version` → typed model → validate. All
  problems are reported at once, each with a path such as `profiles[1].port` (indices are 0-based,
  in file order). TOML syntax errors report line and column.
- **Unknown keys** are kept at every level, including inside actions, and written back on save.
  Each one gets a warning, so typos stand out.
- **Save** writes canonical TOML: keys sorted, actions, key bar buttons and menu items inline, everything else
  as `[table]` / `[[array]]` sections. **Comments are dropped** (ADR 0004). Before writing, the
  previous file is copied to `config.toml.bak`. Saving refuses an invalid config, and refuses to
  overwrite a file whose `schema_version` is newer than the app supports.
- **Newer schema:** a file from a newer Moshammer is refused with a clear message and left untouched.
- **Location:** the app's Documents folder, visible in the Files app under
  *On My iPhone › Moshammer* (`config.toml`, with `config.toml.bak` next to it after a save).
  Hand edits are picked up when the app returns to the foreground (also with a session on
  screen), when the home screen is shown, and at launch.
- **Backup:** a copy of the config is kept in the iPhone's Keychain and survives deleting
  the app; see "Backup and sync" below (ADR 0017).
- **Sync (optional):** the file can also live on one of your hosts, so that a coding agent
  there can edit it; see "Backup and sync" below.
- **Open sessions follow the file** (ADR 0013). After a save in the app or a hand edit that
  was picked up, every open session resolves its host again and takes over what changed for
  it, without reconnecting: the key bar (rebuilt in place; the page stays if it still exists,
  an open arrow pad closes, an armed or locked Ctrl/Alt stays while its key still exists),
  the gesture map, the terminal menu and its button, the scroll settings (an edited `mode`
  replaces one picked in the ⋯ menu),
  `paste_confirm_multiline`, the voice settings, `clipboard_osc52`, `link_open_mode`, the
  theme and `mosh.prediction` (turned off, guesses on screen are taken back at once).
  Connection settings (`host`, `port`, `user`, `ssh_key`, `startup_command`,
  `[profiles.mosh]`) never interrupt a session; its next connection attempt (a reconnect,
  Retry, Reopen) uses them. A changed `transport` applies to sessions opened afterwards. A
  session whose host was deleted or got another `id` keeps running with the settings it has;
  the session list says "host no longer in config".
- **A hand edit with errors does not touch open sessions:** they stay on the last good
  settings and a toast says the file was not loaded. The home screen then shows the issues
  (Retry / Open defaults), and nothing is saved over the file until it loads again.
- **Settings UI:** every setting in this file can be edited in the app (Settings; the host
  editor for `[[profiles]]`). The editors change the same model the file is loaded into and
  save through the same path, so validation, `config.toml.bak` and unknown keys behave exactly
  as for a hand edit (ADR 0013).
- **Broken file:** the app shows the issues and offers *Retry* or *Open defaults*. With the
  defaults open nothing can be saved, so the broken file is never overwritten.
- **Missing file:** `ConfigStore` returns the built-in defaults (`Presets.defaultConfiguration`)
  and writes nothing. The app then writes them once on first launch, so the file exists in the
  Files app. An installation that ran the M1 spike gets the spike's host as its first profile.

## Top level

| Key | Type | Notes |
|---|---|---|
| `schema_version` | integer | Required. Currently `1`. |
| `[app]` | table | App-wide settings. |
| `[zellij_actions]` | table | Named Zellij key bindings. |
| `[[profiles]]` | array | Host profiles. |
| `[[keybars]]` | array | Key bars. |
| `[[gesture_maps]]` | array | Gesture maps. |
| `[[themes]]` | array | Fonts and colours. |
| `[[menus]]` | array | Terminal menus (the ⋯ button). Optional. |
| `[new_hosts]` | table | What a host added in the app starts with. Optional. |

Ids (`id`, and `[zellij_actions]` names) use letters, digits, `-` and `_`. They must be unique
within their list. Other entries refer to them by id.

## `[app]`

| Key | Default | Notes |
|---|---|---|
| `lock_timeout_seconds` | `60` | Face ID lock after this long in the background (ADR 0003). `0` = always. |
| `lock_enabled` | `true` | `false` turns the app lock off (no Face ID on launch or return). |
| `link_open_mode` | `"in_app"` | What a tap on a link does: `in_app` (Safari view), `system` (default browser) or `copy`. Only `http`, `https` and `mailto` links are ever opened; anything else can only be copied. |
| `default_profile` | none | Profile id to open on launch. |
| `keybar_haptics` | `true` | A light tap for every key bar press. `false` turns it off. The app writes the key only when it is `false`. |
| `output_fps` | `30` | The most frames a second in which remote output is drawn, `10` to `120`; `120` = every frame of the display. Lower saves battery and heat while output streams. The echo of a typed key and local scrolling are not limited (ADR 0021). The app writes the key only when it is not `30`. |
| `voice_defaults_v2` | written as `true` | Not a setting: a marker the app writes. A file without it is from a build whose voice default was `review` and which wrote `mode = "review"` into every profile, chosen or not. Such a file gets every profile with `mode = "review"` changed to `auto_send` once, when it is loaded (also when it is imported); the marker is written with the next save. With the marker, `review` stays `review`. To keep `review` in an old hand-kept file, add `voice_defaults_v2 = true` to `[app]` before the first start of the new build. |
| `walking_mode` | `false` | Offers walking mode: what Claude Code says in Zellij panes is read aloud and answered by voice (ADR 0023, 0024). The app writes the key only when it is `true`. |
| `walking_speech_rate` | `1` | How fast walking mode speaks, as a multiple of the normal pace; 0.5 to 2. The app writes the key only when it is not 1. |
| `walking_talk_over` | `"headphones"` | In walking mode, saying "stop" while an agent is read out ends that turn, like the headphone button, and the microphone opens for your reply: `headphones` (only with headphones; on the speaker the microphone hears the read-out itself), `always` or `off`. The app writes the key only when it is not `headphones`. |
| `walking_read_back` | `false` | In walking mode, repeats a spoken message before it is sent; "cancel" or the headphone button drops it. The app writes the key only when it is `true`. |
| `[app.walking_voices]` | none | A table: in walking mode, the voice that reads a Zellij tab's or session's agents. See below. The app writes the table only when it has entries. |

`[app.walking_voices]`: in walking mode, the voice that reads a Zellij tab's or session's agents.
A key is a Zellij tab as `"<zellij session>/<tab name>"`, or a whole Zellij session as
`"<zellij session>"`; the value is an iOS speech voice identifier. A tab's entry wins over its
session's. Voices are chosen on the walking mode start screen. Keys and values must be strings and
must not be empty. The app writes the entries sorted by key.

```toml
[app.walking_voices]
"work/backend" = "com.apple.voice.enhanced.en-US.Ava"
"work" = "com.apple.voice.compact.en-GB.Daniel"
```

## `[[profiles]]`

| Key | Default | Notes |
|---|---|---|
| `id` | required | Stable id. Also the default Zellij session name. |
| `name` | the id | Display name. |
| `host` | required | Host name or address. |
| `port` | `22` | 1–65535. |
| `user` | required | |
| `transport` | `"ssh"` | `ssh` or `mosh`. |
| `prediction` in `[profiles.mosh]` | `"adaptive"` | Local echo. Typed characters (also backspace and cursor left/right) are shown at once instead of after the round trip to the host, and taken back if the host disagrees. `adaptive`: only while the connection is slow (smoothed round trip above 35 ms, until it falls below 25 ms); `always`; `never`. Unconfirmed characters are underlined on slower connections (above 100 ms). Nothing is shown where the host does not echo (passwords), and after Enter, Escape or a control key not until the host has confirmed a character again. Details: `docs/mosh.md`, "Prediction". The app writes the key only when it is not `adaptive`. |
| `ssh_key` | none | Key id in the app's key store. Omit for password auth. |
| `startup_command` | `"zellij attach -c <id>"` | Run after login, and again after every automatic reconnect (so Zellij re-attaches). `""` = plain shell, which cannot be resumed: a reconnect is a new shell. A session opened through the Zellij session picker runs `zellij attach [-c] '<name>'` instead, for that session only. |
| `keybar` | `"claude-zellij"` | Key bar id. |
| `gestures` | `"default"` | Gesture map id. |
| `theme` | `"dracula"` | Theme id. |
| `menu` | `"default"` | Menu id: the terminal's ⋯ menu (see `[[menus]]`). Without a `[[menus]]` entry with the id `default` the built-in default menu is used. The app writes the key only when it is set. |
| `clipboard_osc52` | `"ask"` | What happens when a remote program sets the clipboard (OSC 52): `allow` (copied, toast "Copied N characters"), `ask` (a card: Deny / Always for this host / Allow once; "Always" writes `allow` here), `deny` (ignored). Text only, at most 1 MiB. Read requests are never honoured. Details below. |
| `paste_confirm_multiline` | `true` | Ask before pasting text with line breaks. |

`[profiles.scroll]`, one fixed mode per profile (ADR 0003):

| Key | Default | Notes |
|---|---|---|
| `mode` | `"wheel"` | `wheel` (mouse-wheel events), `keys` (send `up`/`down`), `scrollback` (local; SSH only, a warning with Mosh). |
| `pixels_per_step` | `20.0` | Finger travel per step. Must be > 0. |
| `acceleration` | `1.0` | Multiplier for fast flicks. Must be > 0. |
| `up`, `down` | none | Actions; required when `mode = "keys"`. |

Presets for the settings UI (`Presets.scrollPresets`): wheel; arrow keys; Page Up/Down;
Alt+↑/↓; local scrollback. Zellij scrolls its scrollback on wheel events, so `wheel` is the
right mode for Zellij. Alt+↑/↓ is *not* a Zellij default (it is MoveFocus); that preset only helps
with a Zellij config that binds `Alt Up`/`Alt Down` to `ScrollUp`/`ScrollDown`.

`[profiles.voice]`: `language` = `de` | `en` (default `en`); `mode` = `auto_send` (send when the
dictation ends, without Enter; default) | `auto_send_enter` | `review` (edit before sending);
`activation` = `toggle` (tap the mic key to start, tap again to stop; default) | `push_to_talk`
(hold the mic key to talk; written only when set).

Push-to-talk: rest a finger on the mic key (about 0.15 s; a sideways drag still scrolls the key
bar and never opens the microphone), speak, let go: the dictation ends and goes where `mode`
says. Sliding the finger more than 60 pt away from the key shows "Release to cancel"; letting go
there discards the dictation. A tap only shows "Hold to talk". The first hold ever brings up the
microphone question (and, if needed, the model download) and records nothing; hold again
afterwards. With VoiceOver the mic key stays a toggle. A `voice` action on a gesture is always a
toggle.

Voice input details (ADR 0012): recognition runs on the iPhone (iOS downloads a language's
speech model once, after asking). The `voice` action starts a dictation and, tapped again, ends
it like the panel's Done. `review` puts the text into an editable field with Send / Send + ⏎;
`auto_send` sends the text and one trailing space without Enter; `auto_send_enter` sends the
text, then Enter. The text is sent like a confirmed paste: as a bracketed paste when the remote
program enabled it, otherwise with line breaks turned into spaces, so dictated text never runs
a line by itself. Whitespace is collapsed; words and punctuation are sent as recognised. The
`voice_language_toggle` action switches `language` and saves it to this file; its key bar
button shows `DE` or `EN` instead of its label. Both settings are read when a dictation
starts, so a change applies to sessions that are already open.

OSC 52 details (ADR 0010): with `ask`, a new request replaces one that is still waiting, so a
program that copies repeatedly shows one card, not a stack. A request from a session that is not
on screen (or while the app is locked) waits until that session is shown and is dropped after 10
minutes; with `allow` it is copied right away. Requests that are empty, not valid UTF-8, contain a
NUL byte or exceed 1 MiB are ignored. The app never shows or logs the text.

`[profiles.mosh]`: `server_command` (replaces `mosh-server`, optional), `udp_port_range`
(`[first, last]`, optional), `locale` (passed as `LANG`, default `"en_US.UTF-8"`), `prediction` (local echo, see the table above).

## `[new_hosts]`

What a host added in the app ("Add host") starts with (ADR 0029). The first launch asks how
the app will be used and writes this table; Settings › New hosts changes it. Every key is
optional, and the app writes the table only when it has one. A key that is missing, or that
names something the file does not have (a warning), gives the default of `[[profiles]]`. A
host in the file never changes with it: it only fills in the "Add host" form.

| Key | Default | Notes |
|---|---|---|
| `startup_command` | `"zellij attach -c <id>"` | `""` = plain shell. Any other text is run as it is, on every new host; `<id>` is not replaced. |
| `keybar` | `"claude-zellij"` | Key bar id. |
| `gestures` | `"default"` | Gesture map id. |
| `theme` | `"dracula"` | Theme id. |
| `menu` | `"default"` | Menu id. |
| `[new_hosts.scroll]` | as `[profiles.scroll]` | The same keys and checks as `[profiles.scroll]`. |

The setups the first launch offers:

| Setup | `startup_command` | `keybar` | `gestures` | `scroll.mode` |
|---|---|---|---|---|
| Coding agents in Zellij | (left out: Zellij) | `claude-zellij` | `default` | `wheel` |
| Plain shell | `""` | `plain-shell` | `sessions-only` | `scrollback` |
| Build my own | chosen step by step, starting from Plain shell | | | |

A fresh install has both key bars (`claude-zellij`, `plain-shell`) and both gesture maps
(`default`, `sessions-only`), whichever setup is chosen.

```toml
[new_hosts]
startup_command = ""
keybar = "plain-shell"
gestures = "sessions-only"
theme = "dracula"

[new_hosts.scroll]
mode = "scrollback"
pixels_per_step = 20.0
acceleration = 1.0
```

## Actions

Key bar buttons, gestures, menu entries, scroll keys and `[zellij_actions]` all use one action syntax:

| Action | TOML |
|---|---|
| Key with modifiers | `{ key = "esc" }`, `{ key = "c", ctrl = true }`, `{ key = "up", alt = true, shift = true }` |
| Literal text | `{ text = "/clear", enter = true }`, `{ text = "\u001b[A" }` |
| Sequence | `[{ key = "t", ctrl = true }, { key = "l" }]`, or `{ sequence = [ … ], delay_ms = 50 }` with a delay between steps (0–5000) |
| Sticky modifier | `{ modifier = "ctrl" }` or `"alt"` (tap = one-shot, double tap = lock) |
| Paste | `"paste"` (bracketed paste when the remote app asked for it) |
| Voice input | `"voice"` |
| Toggle voice language | `"voice_language_toggle"` |
| Switch live session | `{ switch_session = "next" }`, `"prev"` (both wrap around), or a number from 1 (position in the session list, in order of opening) |
| Session picker | `"open_session_picker"` (the drawer with the live sessions and "New session") |
| Terminal menu | `"open_menu"`: opens the ⋯ menu (as a sheet). For key bar buttons and gestures; needed when the menu's button is hidden. Not allowed inside a menu. |
| Zellij action | `{ zellij = "tab_next" }`, a name from `[zellij_actions]` |
| Arrow pad (d-pad) | `"dpad"`: **key bar buttons only**; one button that shows the four arrow keys (see `[[keybars]]`) |

Key names: a single character (`"t"`, `":"`, `"/"`) or one of `esc tab enter backspace delete
insert home end page_up page_down up down left right space f1`…`f12`.

`[zellij_actions]` entries may contain only keys, text and sequences: they are sent to Zellij as
input. The defaults follow Zellij's default keybindings, **checked against Zellij 0.45.1**
(`zellij-utils/assets/config/default.kdl`):

| Name | Keys | Zellij binding |
|---|---|---|
| `tab_prev` | Ctrl+t, h, Ctrl+t | tab mode, GoToPreviousTab, back to normal |
| `tab_next` | Ctrl+t, l, Ctrl+t | tab mode, GoToNextTab, back to normal |
| `new_tab` | Ctrl+t, n | NewTab (returns to normal by itself) |
| `scroll_mode` | Ctrl+s | toggles scroll mode |
| `scroll_page_up` / `scroll_page_down` | Page Up / Page Down | PageScrollUp/Down in scroll mode |

Tab mode is left with Ctrl+t rather than Esc or Enter: a lone ESC at the end of a write is
ambiguous to input parsers, and Enter would run a command when Zellij is not running. If you
changed Zellij's keybindings, change `[zellij_actions]` to match.

## `[[keybars]]`

`id`, `name`, then `[[keybars.pages]]` with an optional `name` and `buttons`, a list of
`{ label = "…", action = … }`.

- `label`: short text on the button (`"Esc"`, `"↑"`, `"/clear⏎"`). Keep it short: buttons are as
  wide as their label, and a page scrolls sideways when its buttons do not fit.
- `symbol` (optional): an [SF Symbol](https://developer.apple.com/sf-symbols/) name drawn instead
  of the label, e.g. `symbol = "mic"`, `"doc.on.clipboard"`, `"arrow.up"`,
  `"keyboard.chevron.compact.down"`. The label stays as the VoiceOver name, and is shown when the
  name does not exist on the device's iOS version.
- Buttons with a `{ modifier = … }` action show the sticky state (off / one-shot / locked).
  Buttons whose action is a single arrow, `backspace`, `delete`, `page_up` or `page_down` key
  repeat while held.
- A button with `action = "dpad"` is the **arrow pad**: one button instead of four arrow keys,
  e.g. `{ label = "Arrows", symbol = "dpad", action = "dpad" }`. A tap shows a small pad with
  ↑ ← ↓ → above the bar, over the button; it stays until the button is tapped again (the button
  is tinted meanwhile), the key page changes or another session is shown. The pad's keys send on
  touch down and repeat while held; they are the plain arrow keys, so sticky Ctrl/Alt apply to
  them (Alt armed, then ← = one word left) and application cursor mode is respected. Shortcut:
  press the button, slide up onto an arrow and let go: that arrow is sent once and the pad
  closes. Touches beside the pad go to the terminal as usual. The pad is two rows (↑ above
  ← ↓ →), or one row (← ↑ ↓ →) where there is no room above the bar. `"dpad"` always means
  these four keys and is an error anywhere else (gestures, sequences, scroll keys,
  `[zellij_actions]`). The "Claude Code + Zellij" preset of a fresh install uses it; an existing
  config keeps its four arrow buttons until you change them.
- A bar with several pages gets a page button (`1/2`) at its right edge, next to the
  show/hide-keyboard button; both are always there and are not configurable.

## `[[menus]]`

The terminal screen's ⋯ menu (ADR 0018). `id`, `name`, `items`, and three optional keys for
the button:

| Key | Default | Notes |
|---|---|---|
| `items` | none | The menu's entries, in order (see below). |
| `button_position` | `"top_right"` | `top_right`, `top_left`, `bottom_right`, `bottom_left` (the bottom ones sit just above the key bar) or `hidden`. |
| `button_opacity` | `0.45` | 0.2–1.0: how visible the button is at rest. It is fully opaque while its menu is open. (Before menus were configurable it was 0.65.) |
| `button_style` | `"floating"` | `floating` (the round, blurred disc) or `minimal` (only the three dots, smaller). |

**Which menu a host shows:** its `menu`; without that key the menu with the id `default`;
and when the file has no such menu, the built-in default menu. So a file without `[[menus]]`
shows the menu the app always had. To change the menu of every host, add a menu with the id
`default` (Settings › Menus › + › Default); deleting it brings the built-in one back.

An item is one of:

- **A built-in**, by name: `"sessions"` (or `{ builtin = "sessions" }`). Each one shows only
  when it applies:

  | Name | Entry | Shown |
  |---|---|---|
  | `sessions` | Sessions… (the session picker) | always |
  | `session_list` | one entry per other live session (switch directly) | with two or more sessions |
  | `hosts` | Hosts (the sessions stay connected) | always |
  | `select_text` | Select text (the next drag selects) | always |
  | `debug_hud` | Debug HUD (a switch) | always |
  | `scroll_mode` | Scroll: wheel events, scroll keys, local scrollback (for this session) | always; "Scroll keys" only when the profile has `up`/`down` |
  | `appearance` | Appearance… (the session's theme) | always |
  | `text_larger`, `text_smaller` | Larger text (13 pt) / Smaller text | always |
  | `save_size_to_theme` | Save size to theme "…" | after this session's text size was changed |
  | `reconnect` | Reconnect now | while the session is not connected |
  | `retry_mosh` | Retry Mosh | while a Mosh host runs over the SSH fallback |
  | `close_session` | Close session | always |
  | `keyboard_toggle` | Show keyboard / Hide keyboard | always |
  | `paste` | Paste | always; greyed out while not connected |
  | `config_sync_check` | Check config sync (starts "Check now"; the result is under Settings › Config sync) | when config sync is on |
  | `divider` | a separator line | between two groups that both show something |

  The default menu is `"sessions", "session_list", "hosts", "divider", "select_text",
  "divider", "debug_hud", "scroll_mode", "divider", "appearance", "text_larger",
  "text_smaller", "save_size_to_theme", "divider", "reconnect", "retry_mosh", "close_session"`.
- **An entry of your own:** `{ label = "git status", symbol = "terminal", action = { text =
  "git status", enter = true } }`. `label` is required; `symbol` (optional) is an SF Symbol
  name shown next to it; `action` is any action from the table above except `"dpad"`,
  `{ modifier = … }` and `"open_menu"`. It runs like a key bar button. Entries that type or
  send keys are greyed out while the session is not connected.
- **A submenu:** `{ label = "Zellij", symbol = "square.split.2x1", items = [ … ] }` with
  built-ins and entries of your own. One level only: a submenu cannot hold a submenu. A
  submenu in which nothing applies right now is not shown.

**Hiding the button.** With `button_position = "hidden"` the menu is opened by the action
`"open_menu"`: put it on a key bar button (`{ label = "Menu", symbol = "ellipsis", action =
"open_menu" }`) or a gesture (`two_finger_tap = "open_menu"`). The menu then comes up as a
sheet with the same entries. If a host's menu is hidden and neither its key bar nor its
gesture map has `open_menu`, the file loads with a warning and **the button is shown at the
top right anyway**, so that the menu (Close session, Hosts) cannot get lost.

In the app: Settings › Menus (new from preset, duplicate, rename, export, delete) and the
menu editor (a preview with the real button and menu, the button's position, style and
opacity, add built-in / entry / submenu / divider, drag to reorder); the host editor has a
Menu picker.

## `[[gesture_maps]]`

`id`, `name`, and an optional action for each of `swipe_left`, `swipe_right`,
`two_finger_swipe_left`, `two_finger_swipe_right`, `tap`, `double_tap`, `two_finger_tap`,
`long_press`. A gesture without an action keeps only the app's built-in behaviour.
Default: swipe left/right = Zellij next/previous tab; two-finger swipe left/right = next/previous
live session.

Built-in behaviour, whatever the map says: a vertical drag scrolls (per `[profiles.scroll]`); a tap
on a link opens it and a long press on a link shows Open / Copy / Select text; a long press on
text selects the word under the finger (see below); a three-finger tap toggles the debug HUD. A
tap elsewhere runs `tap`, and without a `tap` action it brings up the keyboard. With a
`double_tap` action, single taps are recognised about a third of a second later (the app has to
wait for a possible second tap).

**Long press and text selection** (ADR 0016). A long press on a word selects it, with or without
a `long_press` action in the map; keep the finger down and drag to extend the selection, or use
the two handles afterwards. The `long_press` action runs when the press lands on an **empty**
cell (a blank or a space), so `long_press = "paste"` pastes from any empty spot and still lets
you select text. The edit menu at the selection has Copy, Select line, Select all on screen,
and Open link when the selection is a URL. ⋯ › Select text starts a selection by dragging
instead. While a selection exists, vertical drags still scroll, and swipes, double taps and
two-finger taps do nothing; a tap outside the selection or anything you type ends it. Copy is
an ordinary copy to the iOS clipboard and is not subject to `clipboard_osc52`. Selection never
sends anything to the remote program. In a full-screen program (Zellij, Claude Code) the
selection stays on the same screen cells while the program repaints; Copy takes what those
cells show at that moment. Pane borders are characters like any other.

## `[[themes]]`

`id`, `name`, `font_family` (default `"Menlo"`), `font_size` (6–48, default 13), `foreground`,
`background`, `cursor` (default: the foreground), `selection` (optional), `palette` (exactly 16
colours: black, red, green, yellow, blue, magenta, cyan, white, then the bright versions).
Colours are `#rrggbb`.

`selection` is the colour of the text selection highlight. It is drawn over the text at 45 %
opacity, so pick a colour, not a shade of the background. Without the key (the default; no
preset sets it) the app uses a blue that suits the background: lighter on dark themes, deeper
on light ones. The app writes the key only when it is set.

`font_family` is one of:

| Value | Font |
|---|---|
| `"JetBrains Mono"`, `"IBM Plex Mono"`, `"Source Code Pro"` | Bundled with the app (SIL OFL 1.1), each with real bold, italic and bold italic faces. |
| `"Menlo"` | Ships with iOS. |
| `"system"` (also `"SF Mono"`) | The system monospaced font. |
| anything else | Used if iOS has a font family of that name; otherwise the system monospaced font. Loads with a warning. |

Names are compared without case, spaces, `-` and `_` (`"jetbrains-mono"` works). The bundled
fonts are the plain families, not Nerd Font builds (ADR 0013): box drawing, block elements and
the Powerline separators U+E0B0–E0B3 are drawn by the app and always fit; other Nerd Font icons
are not available.

`font_size` is the size sessions start with. Pinching the terminal changes the size of that
session only (8–28 pt, in half points); the session's options menu can save it to the theme.

A fresh install has Dracula, Solarized Dark and Solarized Light. "New from preset" in the theme
list adds more: Gruvbox Dark, Nord, Tokyo Night, Catppuccin Mocha and Catppuccin Latte.

## Import and export

- Export the whole file, or one key bar, gesture map, theme or menu as a standalone snippet. Key
  bar, gesture map and menu snippets include the `[zellij_actions]` they use.
- Import merges a snippet or a whole file into the current config. Items with an existing id and
  identical content are skipped. For different content the policy decides: `rename` (default:
  imported as `id-2` and references inside the import are updated), `replace`, or `skip`.
  `[app]` from the import is ignored. If the merged config would not validate, nothing changes.
- Snippets may omit `schema_version`; it then means the current version.
- In the app (Settings › Import and export): exports go through the share sheet as
  `moshammer-config.toml`, `moshammer-keybar-<id>.toml`, `moshammer-gestures-<id>.toml`,
  `moshammer-theme-<id>.toml` or `moshammer-menu-<id>.toml`. Imports come from a file or the clipboard and show a preview first
  (what is new, identical or colliding, and warnings), with the policy as a choice. A whole
  config can instead **replace everything**, `[app]` included; it must then be a complete valid
  file with `schema_version`. Both ways keep the previous file as `config.toml.bak`.

## Backup and sync (ADR 0017)

**Where the config lives.** `config.toml` in the app's Documents folder is the one the app
uses. Two copies can exist beside it:

| Copy | Where | Purpose |
|---|---|---|
| Backup | The iPhone's Keychain (always on) | Survives deleting and reinstalling the app |
| Host file | A path on one of your hosts (optional, off by default) | A coding agent there can edit it |

**Backup in the Keychain.** After every save and every load of a valid file the app stores
the canonical TOML in the Keychain, with the host keys you confirmed (public data). On the
first launch without a `config.toml` (after a reinstall) it asks "Restore your Moshammer
settings?" and shows the backup's date and what it contains. *Restore* writes `config.toml`
(validated like any file) and brings the known hosts back. *Start fresh* begins with the
defaults; the backup stays until you first change a setting and can still be restored under
Settings › Import and export › Backup in Keychain (Restore backup…, Delete backup). A backup
that this version cannot load shows its problems and can be saved as `config.restored.toml`.
The config holds no secrets: SSH keys and saved passwords are Keychain items of their own
and survive a reinstall too. The backup never leaves the iPhone. A config over 256 KiB is
not backed up.

**Sync with a host** (Settings › Config sync). Choose a host and a path (default
`~/.config/moshammer/config.toml`), then:

1. **Push current config to the host.** Creates the folder (mode 0700) and the file (0600).
2. **Check now** should answer "Valid — no changes".
3. **Copy agent instructions** and paste them to your coding agent on the host with your
   request. They are self-contained (file, workflow, complete schema, examples); the same
   text is `docs/config-agent-guide.md`. Nothing needs to be installed on the host.
4. Back in the app, **Check now**: the phone fetches the file and validates it.
   - Valid and changed: a summary of the changes, grouped by hosts, key bars, gestures,
     menus, Zellij actions, themes and app settings; changes to connections, commands, clipboard
     and link rules and the app lock are marked and listed first. **Apply** takes the
     host's version over (previous file → `config.toml.bak`; open sessions follow at once).
     *Copy change summary* copies the list.
   - Not valid: the problems with their paths (syntax errors with line and column). Nothing
     is applied. *Copy issues* gives you a message to paste back to the agent.

Rules of the sync:

- Changes made on the iPhone are pushed by themselves a moment after the save. If the host
  cannot be reached, the status says "Pending push" and the app tries again when it next
  comes to the foreground.
- Changes made on the host are never applied by themselves.
- If both sides changed, you choose: *Use host version*, *Use phone version (overwrite
  host)*, or *Keep both* (the host's version is saved as `config.host.toml` and opened in
  the import preview for a merge).
- Comments and formatting in the host's file are not a change, and stay until the iPhone
  pushes a change of its own (the app writes canonical TOML without comments).
- The app looks at the host when it is opened or comes back to the foreground (after the
  unlock), at most every five minutes, and whenever you tap Check now. It never asks for a
  password or a host key from there: a host that needs one shows "needs sign-in" or "open a
  session once".
- Only `config.toml` is transferred; keys, passwords and known hosts never are. The sync's
  own settings are not in `config.toml`, so a file from the host cannot switch the sync on,
  move it, or change its path. If the sync host's address changes, the sync pauses until
  you confirm it.
- Whoever can write that file on the host can propose changes to your hosts, startup
  commands and key bar macros. That is why every change is reviewed.
- Turning the sync off leaves both files as they are.

## Changing the schema

Bump `Configuration.schemaVersion`, add a `Migration` from the old version to
`MigrationRegistry.standard`, and add a test with a fixture in the old format. Migrations run on
the raw document, so unknown keys pass through.

Also add the new key to `ConfigSchema.tables` (a test fails otherwise) and regenerate
`docs/config-agent-guide.md` (`MOSHAMMER_UPDATE_GOLDEN=1 swift test --filter MoshammerConfigTests`).

## Full example

This file is also a test fixture (`Tests/MoshammerConfigTests/Fixtures/full-example.toml`); keep
the two in sync.

```toml
# Moshammer config, schema v1. Comments are dropped when the settings UI saves this file
# (the previous file is kept as config.toml.bak).
schema_version = 1

[app]
lock_timeout_seconds = 300      # Face ID again after 5 minutes in the background; 0 = always
link_open_mode = "in_app"       # in_app | system | copy
default_profile = "devbox"
voice_defaults_v2 = true        # written by the app; without it, voice mode "review" becomes "auto_send" once

# Named Zellij key bindings (Zellij 0.45.1 defaults). Actions refer to them as { zellij = "name" }.
[zellij_actions]
tab_prev = [{ key = "t", ctrl = true }, { key = "h" }, { key = "t", ctrl = true }]
tab_next = [{ key = "t", ctrl = true }, { key = "l" }, { key = "t", ctrl = true }]
new_tab = [{ key = "t", ctrl = true }, { key = "n" }]
scroll_mode = { key = "s", ctrl = true }
scroll_page_up = { key = "page_up" }
scroll_page_down = { key = "page_down" }

[[profiles]]
id = "devbox"                   # stable id: letters, digits, - and _
name = "Dev box"
host = "dev.example.com"
port = 22
user = "alice"
transport = "mosh"              # ssh | mosh
ssh_key = "ed25519-main"        # key id in the app's key store; omit for password auth
startup_command = "zellij attach -c devbox"   # "" = plain shell
keybar = "claude-zellij"
gestures = "default"
theme = "dracula"
menu = "compact"                # a [[menus]] id; omit for the default menu
clipboard_osc52 = "ask"         # allow | ask | deny
paste_confirm_multiline = true

[profiles.scroll]
mode = "wheel"                  # wheel | keys | scrollback
pixels_per_step = 20.0
acceleration = 1.5

[profiles.voice]
language = "de"                 # de | en
mode = "auto_send_enter"        # auto_send | auto_send_enter | review
activation = "push_to_talk"     # toggle | push_to_talk

[profiles.mosh]
server_command = "/usr/local/bin/mosh-server"
prediction = "always"           # adaptive | always | never: typed characters before the host confirms them
udp_port_range = [60001, 60010]
locale = "de_DE.UTF-8"

[[profiles]]
id = "pi"
name = "Raspberry Pi"
host = "10.0.0.5"
port = 2222
user = "pi"
transport = "ssh"
startup_command = ""
keybar = "claude-zellij"
gestures = "default"
theme = "solarized-light"
clipboard_osc52 = "deny"
paste_confirm_multiline = false

[profiles.scroll]
mode = "keys"
pixels_per_step = 30.0
acceleration = 1.0
up = { key = "page_up" }
down = { key = "page_down" }

[[keybars]]
id = "claude-zellij"
name = "Claude Code + Zellij"

[[keybars.pages]]
name = "Main"
buttons = [
  { label = "Esc", action = { key = "esc" } },
  { label = "Tab", action = { key = "tab" } },
  { label = "Ctrl", action = { modifier = "ctrl" } },
  { label = "Alt", action = { modifier = "alt" } },
  { label = ":", action = { key = ":" } },
  { label = "/", action = { key = "/" } },
  { label = "Arrows", symbol = "dpad", action = "dpad" },   # the four arrow keys, in a pad above the bar
  { label = "/clear⏎", action = { text = "/clear", enter = true } },
  { label = "◀ Tab", action = { zellij = "tab_prev" } },
  { label = "Tab ▶", action = { zellij = "tab_next" } },
  { label = "Paste", symbol = "doc.on.clipboard", action = "paste" },   # SF Symbol instead of text
  { label = "Mic", symbol = "mic", action = "voice" },
]

[[keybars.pages]]
name = "More"
buttons = [
  { label = "Scroll", action = { zellij = "scroll_mode" } },
  { label = "Sessions", action = "open_session_picker" },
  { label = "^C", action = { key = "c", ctrl = true } },
  { label = "ESC [A", action = { text = "\u001b[A" } },
  { label = "y⏎ slow", action = { sequence = [{ text = "y" }, { key = "enter" }], delay_ms = 50 } },
  { label = "Session 1", action = { switch_session = 1 } },
  { label = "DE/EN", action = "voice_language_toggle" },
  { label = "Menu", symbol = "ellipsis", action = "open_menu" },   # opens the ⋯ menu (for a hidden button)
]

[[gesture_maps]]
id = "default"
name = "Default"
swipe_left = { zellij = "tab_next" }
swipe_right = { zellij = "tab_prev" }
two_finger_swipe_left = { switch_session = "next" }
two_finger_swipe_right = { switch_session = "prev" }
two_finger_tap = "open_session_picker"
long_press = "paste"

# The terminal's ⋯ menu. A host without `menu` uses the menu with the id "default",
# or the built-in default menu when the file has none.
[[menus]]
id = "compact"
name = "Compact"
button_position = "top_left"    # top_right | top_left | bottom_right | bottom_left | hidden
button_opacity = 0.3            # 0.2–1.0 while idle; fully opaque while the menu is open
button_style = "minimal"        # floating | minimal
items = [
  "sessions", "session_list", "hosts", "divider",          # built-in items, by name
  { label = "git status", symbol = "terminal", action = { text = "git status", enter = true } },
  { label = "Zellij", symbol = "square.split.2x1", items = [{ label = "New tab", action = { zellij = "new_tab" } }, { label = "Scroll mode", symbol = "scroll", action = { zellij = "scroll_mode" } }, "paste"] },
  "divider",
  "select_text", "scroll_mode", "appearance", "divider",
  "reconnect", "retry_mosh", "close_session",
]

[[themes]]
id = "dracula"
name = "Dracula"
font_family = "Menlo"
font_size = 13
foreground = "#f8f8f2"
background = "#282a36"
cursor = "#f8f8f2"
palette = [
  "#21222c", "#ff5555", "#50fa7b", "#f1fa8c", "#bd93f9", "#ff79c6", "#8be9fd", "#f8f8f2",
  "#6272a4", "#ff6e6e", "#69ff94", "#ffffa5", "#d6acff", "#ff92df", "#a4ffff", "#ffffff",
]

[[themes]]
id = "solarized-light"
name = "Solarized Light"
font_family = "Menlo"
font_size = 14.5
foreground = "#657b83"
background = "#fdf6e3"
cursor = "#586e75"
palette = [
  "#073642", "#dc322f", "#859900", "#b58900", "#268bd2", "#d33682", "#2aa198", "#eee8d5",
  "#002b36", "#cb4b16", "#586e75", "#657b83", "#839496", "#6c71c4", "#93a1a1", "#fdf6e3",
]
```

The default file for a fresh install is
`Tests/MoshammerConfigTests/Fixtures/default-config.toml` (golden test; regenerate with
`MOSHAMMER_UPDATE_GOLDEN=1 swift test --filter MoshammerConfigTests`).
