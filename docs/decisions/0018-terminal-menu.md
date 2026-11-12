# 0018 — Configurable terminal menu

Date: 2026-11-11

## Context
The maintainer asked: "I'd like to have the options bar on the upper right also customizable", like
the key bar, which lives in `config.toml` and has an editor. The ⋯ menu of the terminal
screen was hard-coded in `TerminalScreen.swift`: five groups (Sessions… / the other live
sessions / Hosts; Select text; Debug HUD / Scroll; Appearance… / Larger text / Smaller text /
Save size to theme; Reconnect now / Retry Mosh / Close session). Its floating button also
covers the right end of the terminal's first row (Zellij's tab bar). None of the UI can be
tried on Linux, so the menu's rules are pure code with tests and the views only draw them.

## Decisions

### Config (additive, schema stays v1)
- **`[[menus]]`**, analogous to `[[keybars]]`: `id`, `name`, `items = [ … ]`, and the button's
  `button_position`, `button_opacity`, `button_style`. Profiles get an optional `menu = "<id>"`.
- **An item is one of three things:**
  - a **built-in**, by name: a plain string (`"sessions"`), or `{ builtin = "sessions" }`
    (the long form; written only when the item carries unknown keys);
  - a **custom entry** `{ label, symbol?, action }` with the action model of key bar buttons
    and gestures;
  - a **submenu** `{ label, symbol?, items = [ … ] }`, one level deep. It may hold built-ins
    and custom entries. A submenu inside a submenu is a validation error.
- **Built-ins** (`MenuBuiltin`), one name per thing the menu could do, each with its own rule
  for when it shows (an item that does not apply is left out, as before):

  | Name | Shows | When |
  |---|---|---|
  | `sessions` | Sessions… | always |
  | `session_list` | one entry per other live session | with two or more sessions |
  | `hosts` | Hosts | always |
  | `select_text` | Select text | always |
  | `debug_hud` | Debug HUD (a switch) | always |
  | `scroll_mode` | Scroll (a picker: wheel, scroll keys, local scrollback) | always; "Scroll keys" only when the profile has them |
  | `appearance` | Appearance… | always |
  | `text_larger` | Larger text (13 pt) | always |
  | `text_smaller` | Smaller text | always |
  | `save_size_to_theme` | Save size to theme "…" | after the session's text size was changed |
  | `reconnect` | Reconnect now | while the session is not connected |
  | `retry_mosh` | Retry Mosh | while a Mosh host runs over the SSH fallback |
  | `close_session` | Close session | always |
  | `keyboard_toggle` | Show keyboard / Hide keyboard | always (new) |
  | `paste` | Paste | always; disabled while not connected (new) |
  | `config_sync_check` | Check config sync | when config sync is switched on (new) |
  | `divider` | a separator | between two groups that both show something |

  `reconnect` and `retry_mosh` are two names because they were two entries with different
  rules. The three "new" ones existed elsewhere (key bar, Settings); they are not in the
  default menu.
- **The default menu** (`Presets.defaultMenu`, id `default`) is the old menu: the same
  items in the same order (a test pins the list). **A profile without `menu` shows the menu
  with the id `default`, and the built-in default when the file has none.** So an existing
  file without `[[menus]]` behaves as before and is written back byte-identical (`menu` is
  written only when set, the button keys only when they differ from the defaults). An explicit
  `menu = "default"` without such an entry is also the built-in; any other id that does not
  exist is an error, like `keybar`.
- **Fresh installs get `[[menus]]` with the default menu written out**, as they get the key
  bar preset: the convention for presets is "in the file, editable". Consequence: a later
  build that adds a built-in to the default menu reaches existing files without `[[menus]]`
  and not those that have the entry.
- **Deleting the `default` menu is always allowed** (its hosts fall back to the built-in);
  any other menu is guarded like key bars ("Used by …").
- **Custom entries may use every action except `dpad`, `{ modifier = … }` and `open_menu`**
  (validation error with the reason: a menu entry runs once, there is nothing to arm or to
  hold open). Entries that send input (key, text, sequence, paste) are disabled while the
  session is not connected; session and voice actions stay enabled.

### The button
- `button_position`: `top_right` (default), `top_left`, `bottom_right`, `bottom_left`,
  `hidden`. Bottom positions sit just above the key bar.
- `button_opacity` (0.2–1.0): the button at rest. **Default 0.45, down from the hard-coded
  0.65**, and the button is fully opaque while its menu is open. This is the one visible
  change for existing users, and it is deliberate: it makes the first row under the button
  readable without moving anything. `button_opacity = 0.65` restores the old look.
- `button_style`: `floating` (the blurred disc, default) or `minimal` (only the three dots,
  smaller, with a shadow; same touch area).
- **`hidden` needs another way in.** New unit action **`"open_menu"`** for key bar buttons
  and gestures (also offered by the action editor). Validation **warns** (does not fail) when
  a profile's menu is hidden and neither its key bar nor its gesture map has `open_menu`,
  and **the app then shows the button at the top right anyway**
  (`TerminalMenuButton.shown(menuOpensWithoutButton:)`), so nobody can lock themselves out of
  Close session and Hosts. The check uses the mapped key bar and gestures, so an `open_menu`
  inside a sequence counts and a button that could not be mapped does not.
- **`open_menu` shows the menu as a sheet**, not as a pop-up: SwiftUI's `Menu` cannot be
  opened from code, and with a hidden button there is nothing to anchor it to. The sheet
  lists the same resolved entries (groups as sections, a submenu as a disclosure group, the
  scroll picker and the HUD switch in place). Switches and the picker apply at once and leave
  the sheet open; every other entry closes the sheet first and runs afterwards (it may open
  a sheet of its own).

### Runtime
- **`SessionKit/Menu/TerminalMenuModel.swift`** (pure, tested): `TerminalMenuModel` maps the
  config menu (Zellij references resolved, like `KeyBarModel`); `entries(for:
  TerminalMenuState)` returns what is visible now, with titles, symbols, enabled state and a
  `TerminalMenuCommand`; dividers are normalised (none at the ends, never two in a row) and a
  submenu without visible entries is left out. `TerminalMenuState` carries what the rules
  need: connected, Mosh fallback, the other sessions, HUD, scroll choice and whether scroll
  keys exist, text size, the theme name when the size can be saved, keyboard, sync on.
- `SessionInputPlan` has `menu` and `menuButton` (with the fallback). `SessionProfile` has
  `menu`.
- **The app** (`TerminalMenuViews.swift`) draws the entries inside a `Menu` or a `List` and
  hands commands to `TerminalScreen.perform`: built-ins call the handlers the old menu
  called; a custom entry calls `TerminalView.perform(action)`, the key bar's path into
  `InputController`. `open_menu` is an `InputEffect` handled next to `openSessionPicker`.
- **Live refresh** (ADR 0013, Changes): `SessionSettingsUpdate.menu` when the mapped menu or
  the effective button differs. The terminal screen reads both from the session model, so a
  saved or hand-edited menu applies to open sessions at once; a menu another host uses, a
  rename, or writing the default menu into the file changes nothing.

### Settings UI
- Settings › **Menus** (`ItemListView`, kind `menu`): new from preset ("Default", "Compact"),
  "Short menu", duplicate, rename, export, delete (guard as above).
- **`MenuEditorView`**: preview (a strip of terminal with a full first row and the real
  button, which opens the real menu without doing anything; a switch shows the items of
  every state), name, button position / style / opacity, the items (drag reorder, swipe to
  remove, touch and hold to move into or out of a submenu), "Add item" (built-in from a
  picker with a one-line description and availability per item, entry of your own through
  the action editor, submenu, divider), one section per submenu. Draft → validate → save
  through `AppModel.apply`, as every editor. The editing operations are pure
  (`TerminalMenu.addItem`, `moveItems`, `moveItem(at:toSubmenu:)`, …).
- Host editor: a Menu picker ("Default" or a menu) with "Edit …".
- Import/export: "One menu" (snippet with the Zellij actions its entries use);
  `ImportChange.Kind.menu`. The change summary has a "Menus" group.
- Agent instructions and schema reference: `[[menus]]`, the item forms, every built-in name
  with its rule, `open_menu`, and a sixth worked example.

## Consequences
- The default button is more translucent than before (see above).
- Two renderings of one model (pop-up menu, sheet). They cannot diverge in content; they do
  differ in look.
- `config_sync_check` only starts the check and says where the result is; the menu does not
  show the outcome.
- An entry that cannot be mapped (a file that slipped past validation) costs that entry and
  shows the usual "Config: …" toast.
- Device-unverified: everything in `TerminalMenuViews.swift` and `MenuEditorView.swift`, in
  particular whether the button turns opaque while its menu is open (it relies on the menu's
  content appearing and disappearing; a timer returns it to rest after 10 s at the latest),
  the bottom positions above the key bar and the keyboard, and the sheet. MANUAL_TESTS
  "Terminal menu".
