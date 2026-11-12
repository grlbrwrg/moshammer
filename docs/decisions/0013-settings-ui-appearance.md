# 0013 — M9: settings UI, fonts, themes, import/export, app icon

Date: 2026-11-10

## Context
M9 asks for a settings UI over everything in `config.toml`, import/export, bundled fonts "with
Nerd Font glyphs", font size by pinch, and palette presets. The config model, its validation,
unknown-key preservation and the import/export functions already existed (M0–M4). None of the
UI can be tried on Linux, so as much as possible is pure code with tests, and the views only
call it.

## Structure
- **`MoshammerConfig` (pure, tested)**
  - `Editing/ActionDraft.swift`: the action editor's model (`ActionDraft` ↔ `Action` for every
    kind, nested sequences, unknown keys kept while the kind stays), `TextEscapes` (`\e`, `\n`,
    `\xNN` in text fields), `Action.summary` for list rows.
  - `Editing/ConfigEditing.swift`: "used by" and delete guards, duplicate, new from preset
    (adds the Zellij actions a preset needs), renaming a Zellij action with all its references,
    `ListMove` (SwiftUI `onMove` semantics), button/page moves on `KeyBar`.
  - `ImportPreview.swift`: `previewImport` (per-item outcome, collision and change counts),
    `looksLikeWholeConfig`, `replacement(from:)`, `ExportItem` (file names and text).
  - `FontCatalog.swift`: the `font_family` vocabulary and the bundled families' faces.
  - `Presets`: five more themes, a "Plain shell" key bar, a "Sessions only" gesture map.
- **`TerminalCore/Input/PinchRecognizer`**, **`SessionKit/Input/FontSizing`** (pure, tested).
- **`MoshammerApp/Appearance`**: `ItemListView` (key bars, gesture maps, themes),
  `KeyBarEditorView` + `ButtonEditorSheet`, `ActionEditor` (the reusable action editor),
  `GestureMapEditorView`, `ZellijActionsView`, `ThemeEditorView` + `ThemePreview`,
  `ImportExportView`. `SettingsView` links to them; the host editor has "Edit…" rows and the
  remaining scroll fields; the terminal's options menu has "Appearance…".

## Decisions
- **Editors edit a draft and save through `AppModel.apply`.** Each editor copies its item,
  validates the whole config with `Configuration.validate()` on Save (errors listed with their
  paths, rows with a problem marked), and then takes the normal save path: hand-edit check,
  comment-loss question, `config.toml.bak`. No editor touches `extra`, so unknown keys survive
  (test: `EditorUnknownKeysTests`). Lists (duplicate, delete, rename, new from preset) and the
  app settings save at once. An editor with unsaved changes replaces Back by Cancel and asks.
- **Sheets do not save.** A sheet (button, single action, Zellij action, import preview, the
  terminal's theme editor) hands its result to the screen below, which saves after the sheet
  is gone. The save's alerts hang on that screen and could not appear above a sheet.
- **Ids are fixed** after creation, as for profiles; "Rename" changes the display name. Zellij
  action names can be renamed (references follow).
- **Delete guard:** a key bar, gesture map or theme used by a host, and a Zellij action used by
  a button, gesture or scroll key, cannot be deleted; the alert names the users.
- **Key bar preview** is the real `KeyBarView`; **theme preview** is drawn by the real
  `RowRasterizer`/`TerminalFontSet` from hand-made cells (no engine), so fonts, metrics, box
  drawing and colours are what a session shows.
- **Fonts: plain OFL families, no Nerd Font builds.** Bundled (Regular, Bold, Italic, Bold
  Italic; 2.5 MB together), unmodified from the projects' GitHub releases, pinned and
  SHA-256-checked by `Scripts/fetch-fonts.sh`, committed under `Support/Fonts` with their
  licence files (which also ship in the app bundle):

  | Family | Version | Licence |
  |---|---|---|
  | JetBrains Mono | 2.304 | SIL OFL 1.1 |
  | IBM Plex Mono | 1.1.0 | SIL OFL 1.1 |
  | Source Code Pro | 2.042R-u / 1.062R-i | SIL OFL 1.1 |

  Nerd Fonts' own licence audit (`license-audit.md`, v3.4.0) lists the glyph sets every patched
  font and "Symbols Nerd Font" contain: **Codicons and Font Awesome are CC BY 4.0, Font Logos
  is "Unlicensed"** (third-party trademarks), next to MIT, Apache-2.0 and OFL sets. CC BY is
  not on CLAUDE.md's list, so neither patched fonts nor the symbols-only font are bundled.
  **Open question for the maintainer:** allow CC BY 4.0 (attribution in the app) for fonts, or build a
  symbols font from the MIT/Apache/OFL sets only (Powerline Extra, Octicons, Devicons, Seti-UI,
  Material Design Icons, Weather Icons, Pomicons). Until then PLAN's "with Nerd Font glyphs"
  is met only for what the app draws itself.
- **Powerline separators stay procedural.** U+E0B0–E0B3, box drawing and block elements are
  drawn from `BoxDrawingGeometry` whatever the font has (verified on device in M1; they tile
  exactly). Any other private-use glyph goes through the font like every character: one cell,
  drawn unscaled; from a fallback font it is centred, and shrunk only when wider than its cell.
- **Font registration** is lazy (`BundledFonts.registered`, `CTFontManagerRegisterFontsForURL`
  per file in the bundle root) rather than `UIAppFonts`: no list in Info.plist to keep in sync.
  `TerminalFontSet` creates faces by exact PostScript name and falls back to the system
  monospaced font; an unknown `font_family` is a validation warning, never an error.
- **A session's font now follows its theme** (`font_family`; before M9 the options menu chose
  between SF Mono and Menlo and ignored it). The default theme says Menlo.
- **Pinch changes the session, not the theme.** The size follows the fingers in 0.5 pt steps
  within 8–28 pt and is applied at once; the grid resize is debounced by the existing 80 ms
  layout debounce. It lasts for that session. "Save size to theme" in the options menu writes
  it to the theme (and so to every session using it). Writing the theme on every pinch would
  rewrite `config.toml` from a gesture and change other hosts unasked.
- **Pinch vs. scroll:** `PinchRecognizer` sees every touch next to `GestureRecognizer`. With
  exactly two fingers it compares the change of their distance with the travel of their
  midpoint: a pinch begins at ≥ 24 pt spread that is ≥ 1.5 × the travel; 30 pt of travel first
  makes the sequence a scroll or swipe for good. When a pinch begins the other recogniser's
  gesture is cancelled (no tap, swipe or momentum), and the pinch owns the touches until all
  fingers are up.
- **A saved theme applies to live sessions** (`SessionManager.themeSaved`): engine colours and
  palette, the colour behind the grid, font and size. Key bar and gesture changes still need a
  new session (ADR 0010). *(Replaced on 2026-11-11: everything applies live; see Changes.)*
- **`app.keybar_haptics`** (bool, default `true`): additive, no schema bump. Written only when
  `false`, so existing files and the golden fixture stay byte-identical.
- **Export** writes a temporary file (`tmp/export/moshammer-keybar-<id>.toml`, …) and opens
  `UIActivityViewController`. **Import** uses the file importer (`.toml` has no system type, so
  plain text and any file are selectable; non-UTF-8 and files over 1 MiB are refused) or the
  clipboard, then a preview sheet. A whole config can be merged (default) or replace everything
  after an explicit confirmation. The app is not registered as an opener for `.toml` files.
- **App icon:** `Support/AppIcon.png`, 1024 px, drawn by `the user-supplied artwork (the generator script was removed on 2026-11-11)` from plain
  geometry (no fonts, no third-party art), wired as `iconPath` in `xtool.yml`.

## Consequences
- Nerd Font icons other than the Powerline separators do not render (see the open question).
- `app.default_profile` can be set in the UI, but nothing opens it at launch yet.
- `SessionModel.resolved`/`themeColors` became mutable for the live theme update.
- Replacing the whole config leaves saved passwords of removed hosts in the Keychain.
- Device-unverified: everything in `MoshammerApp/Appearance`; see MANUAL_TESTS "M9".

## Changes

### 2026-11-11 — open sessions follow the config
The maintainer asked: "can the bar refresh for existing sessions when it is edited?" The decision
above ("Key bar and gesture changes still need a new session") and ADR 0010's "Config edits"
are replaced:

- **Every save and every successful reload refreshes the open sessions.** `AppModel.commit`
  (all editors, the host editor, lists, import, "Always for this host", the voice language)
  and `AppModel.adopt` (reload after a hand edit, Retry) call
  `SessionManager.configurationChanged`. Each session resolves its profile again and applies
  the difference; nothing reconnects.
- **What changed is decided in `SessionKit`** (`SessionSettingsRefresh`, pure, tested): the
  old and the new `SessionProfile` are compared *as the session uses them* (key bar model,
  gesture actions and scroll configuration after `[zellij_actions]` are resolved), so an
  unrelated edit lists nothing and touches nothing. Updates: `keyBar`, `gestures`, `scroll`,
  `pasteConfirmation`, `voice`, `clipboardPolicy`, `linkOpenMode`, `theme`, `connection`,
  `name`. `SessionModel.refreshSettings` applies them to the model, and
  `TerminalViewController.settingsChanged` to the views of the session on screen; a session
  that is not on screen picks everything up when it is shown.
- **Key bar:** `KeyBarView.configure` rebuilds it in place. The page index stays if the page
  still exists; an open arrow pad closes; a repeating key stops. Sticky modifiers keep their
  state (armed or locked) while a key for them still exists on any page or as a gesture; one
  whose key is gone is turned off (`InputController.clearModifiers(except:)`), because it
  could not be turned off by hand any more.
- **Scroll:** step size, acceleration and keys apply as they are. An edited `mode` replaces
  a mode picked in the session's ⋯ menu (the edit is the newer wish); a picked "Scroll keys"
  falls back to the profile's mode when the profile has no keys any more.
- **Gestures, paste rule, clipboard policy, link mode:** from the next gesture, paste,
  request or tap. A refresh cannot coincide with a gesture in progress (it happens on a save
  from a settings screen or sheet, or when the app becomes active), and a dictation reads
  its settings when it starts (ADR 0012). A clipboard request that is waiting for an answer
  is resolved by the new policy, as with "Always for this host".
- **Theme:** as `themeSaved` did (which stays), now also for a hand edit and for a host that
  was pointed at another theme. The text size returns to the theme's only when the theme
  itself changed.
- **Connection fields** (`host`, `port`, `user`, `ssh_key`, `startup_command`,
  `[profiles.mosh]`) are listed as `connection` and applied to the session's plan; the next
  attempt (`SessionModel.makeConnection`: reconnect, Retry, Reopen) reads it. No reconnect
  is triggered. **The transport kind stays** what the session was opened with
  (`ProfileConnectionPlan.refreshed`): how a session resumes and is restored was fixed then;
  SSH ↔ Mosh applies to sessions opened afterwards. A session's own startup command (Zellij
  picker) survives. Not followed: whether the session "resumes a remote session" (decides
  the "New shell" notice) is still what it was when the session was opened.
- **Profile deleted or its id changed:** the session is a live connection and keeps running
  with its last settings (no updates at all, also not for a key bar it still names);
  `profileMissing` shows "host no longer in config" in the session list. If a profile with
  that id reappears, the session follows it again. After the app was ended such a session
  is not restored (as before: restore goes by profile id).
- **Settings that cannot be used** (a button or gesture that cannot be mapped) cost that one
  item and show the same toast as when a session is opened with them, once per new set of
  issues.
- **Hand edits are picked up with a session on screen** (`reloadIfChangedOutside` no longer
  skips while the terminal is shown; it runs when the app becomes active). **A file with
  errors disturbs no session:** `configuration` stays the last good one, nothing is
  refreshed, the terminal shows a toast, and the home screen shows the issues as before.
  New: while the file on disk has errors, `apply` refuses to save (a save from a running
  session would otherwise have replaced the user's file with the last good config).
  "Open defaults" does not refresh sessions either. The config error screen has "Back to
  the open sessions" while there are any.
- Device-unverified: MANUAL_TESTS "Live config refresh".

### 2026-11-11 — the terminal menu follows too
`SessionSettingsUpdate.menu` (ADR 0018): the ⋯ menu's items, what its entries send and where
its button is are compared as the session uses them and apply to open sessions at once. The
terminal screen reads them from the session model, so the view controller has nothing to do.

## Status
The maintainer decided on 2026-11-10: no Nerd Font icons. The three plain OFL fonts stay; no CC BY glyph sets are bundled.
