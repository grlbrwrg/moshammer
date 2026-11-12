# 0016 — Text selection and copy

Date: 2026-11-11

## Context
PLAN listed "native long-press text selection" as a v1 non-goal. The maintainer asked for it: "can we
enable text marking and copying from the terminal?" The terminal is our own view (row layers
drawn with CoreText, raw touches through `GestureRecognizer`), so there is no system text view
to borrow selection from. libghostty-vt 1.0 has selection support in its C API. None of the
UI can be tried on Linux.

## Structure
- **`TerminalCore/Engine`**: `TerminalEngine` gained `selectWord`, `setSelection`,
  `extendSelection`, `moveSelection`, `selectLineOfSelection`, `clearSelection`, `selection`
  and `selectedText`; implemented in `GhosttyTerminalEngine+Selection.swift`.
- **`TerminalCore/Selection`** (pure): `SelectionPoint`, `TerminalSelection` (ordering,
  moving an end with swap, extending from an anchor), `SelectionLayout` (cells ↔ points:
  highlight rectangles, handle positions, handle hit-testing, drag targets, auto-scroll edge).
- **`SessionKit/Selection`** (pure): `SelectionRules` (what a long press does, which gestures
  a selection suppresses, when a drag auto-scrolls, a link's cells as a selection, when "Open
  link" is offered, the text of the VoiceOver copy actions) and `SelectionTint` (highlight
  colour).
- **`MoshammerApp/Terminal`**: `TerminalView+Selection.swift` (state, touches it owns, edit
  menu, copy), `SelectionOverlay.swift` (two kinds of layer). Hooks: three lines in
  `touchesChanged`, the `dispatch` loop, `tapped`/`longPressed`, `withInput`, `attach`/`detach`,
  one line after a drawn frame. Thresholds, scrolling, the display link, the rasterizer and
  the key bar are unchanged.

## Decisions

### How the engine keeps a selection
- **Tracked grid references, not the terminal's own selection.** Installing the selection
  with `GHOSTTY_TERMINAL_OPT_SELECTION` makes libghostty's render state report a full redraw
  for every change (it sets a screen-level dirty flag), so each cell a handle moves would
  rasterise every row. Instead the two ends are `GhosttyTrackedGridRef`s: libghostty moves
  them with their cells when output scrolls the screen or the scrollback is pruned, and the
  render state never hears of them (test: `selectingDoesNotDirtyTheRenderState`). A second
  pair is the **anchor** (the word, link or line a selection started from). Word and line
  boundaries (`ghostty_terminal_select_word` / `_select_line`) and the text
  (`ghostty_formatter_*`, plain, unwrap, trim: what Ghostty itself copies) are the library's.
- **Output while selected, primary screen:** the selection follows its text, into the
  scrollback too; an end may be outside the viewport (rows < 0). It ends when the text leaves
  the scrollback.
- **Output while selected, in-place repaints (Zellij, Claude Code, any full-screen program):**
  the selection **stays on the same cells and Copy takes what those cells show then.** What
  is highlighted is what is copied; nothing is cleared behind the user's back. A spinner or a
  streaming answer elsewhere on the screen changes nothing (test with repeated spinner
  frames); if the selected rows themselves are rewritten, the highlight stays and its text is
  the new text. Clearing on overwrite was rejected: Claude Code repaints its whole region
  several times a second, and a selection that vanishes while a finger moves to "Copy" is
  unusable. The same holds when Zellij scrolls a pane on wheel events: the pane's content
  moves under a highlight that stays put.
- **The selection ends by itself** when the grid is resized, when the program switches
  between the primary and the alternate screen, and when its last row scrolls off a screen
  that has no scrollback. For the last case libghostty parks a tracked reference in the
  screen's top-left corner instead of discarding it; a third reference (the *probe*, in the
  last column of the end's row) detects that. A selection whose *first* rows scrolled off
  such a screen now starts at the top-left, which is what is left of it.
- **No pane awareness.** Zellij's pane borders are characters like any other; a selection
  across two panes copies both and the border between. Word selection stops at `│`
  (U+2502 is one of libghostty's word boundaries), so a word never runs into the next pane.
  A possible refinement is block (rectangle) selection, which the library also has.

### Words
libghostty's default boundaries: whitespace, quotes (single, double, backtick), `| : ; ,`,
brackets `( ) [ ] { } < >`, `$` and the box-drawing bar `│`. So
`/home/user/file.txt`, `foo-bar_baz`, `~/.config/x.toml`, `user@host`, `v1.2.3` and `a=b` are
one word each, and `src/main.swift:12:5` gives the path without the position. A URL is split
at its colon (`https` / `//example.com/…`): URLs are selected as links (below), and the long
press on one shows the link sheet first anyway. Kept as the library has them; a custom list
can be passed later (`boundary_codepoints`). Boundary characters select as runs of their own,
blanks included, which is why a long press on a blank or a space does not select.

### Starting
- **Long press on text selects the word** and enters selection mode, with the existing
  haptic. This holds whatever the gesture map says: selection has to work with no setup, and
  a long press on a word means "this word" everywhere on iOS.
- **`long_press` in the gesture map still runs on an empty cell** (a blank or a space), so
  `long_press = "paste"` pastes from any empty spot. On text it selects. While a selection
  exists the mapped action is off. As for links, a press in the upper or lower part of an
  empty row also looks at the row next to it, so a near miss between two lines selects
  rather than pastes.
- **Long press on a link** shows the sheet as before (Open / Copy), now with **Select
  text**: the link's cells become the selection.
- **⋯ › Select text** arms selection: the next one-finger drag selects from where it starts
  (cell by cell, in any direction: this one drag does not scroll); a tap cancels. The
  touch belongs to the selection from the moment it lands, so it is not a long press.
- **No double-tap-to-select:** double tap is a mappable gesture.

### Adjusting
- **While the long-press finger stays down** the selection reaches from the pressed word to
  the cell under the finger, **cell by cell**, and shrinks back to the word. Whole-word steps
  were considered; terminal text is mostly paths, hashes and code, where the wanted end is
  often inside a "word".
- **Two handles** after the finger lifts: the start's stem on the left edge of the first
  cell with a knob above, the end's on the right edge of the last cell with a knob below
  (in the first/last row the knob is drawn at the stem's other end, where it is not
  clipped). A touch within 22 pt of a stem or knob grabs it (44 pt target; the nearer handle
  when both are in reach). A grabbed handle keeps its offset to the finger and snaps to the
  nearest cell boundary. Dragging one past the other swaps them; the finger keeps what is
  now the other handle.
- **Auto-scroll:** a drag within 28 pt of the top or bottom edge scrolls the local scrollback
  one row every 60 ms, when the session's scroll mode is local scrollback and there is
  something to scroll to. It calls the engine's viewport scroll directly; the scroll
  gesture's translator and momentum are not involved. In wheel and key modes nothing
  scrolls: that would mean sending the remote program input from a selection drag.
- No magnifier.

### While a selection exists
- **Vertical drags outside the handles scroll as always**, through the profile's scroll mode
  (local scrollback, or wheel events to Zellij).
- **Horizontal swipes, double taps and two-finger taps do nothing**: they run gesture-map
  actions (switch a Zellij tab, a session), which would be accidents next to a handle.
  Pinch still changes the text size (and so ends the selection through the resize).
- **A tap** inside the selection brings the menu back; outside it ends the selection.
  Neither opens a link, runs the `tap` action or moves the keyboard.
- **Selection is local.** No code path of it writes to the transport, with mouse reporting
  on or off. Identical over SSH and Mosh.

### Menu and copy
- **`UIEditMenuInteraction`** at the selection whenever one exists and no finger is down:
  **Copy**, **Open link** (only when the whole selection is one URL that `LinkDetector`
  finds and `LinkOpenPolicy` allows: http, https, mailto), **Select line** (the logical line
  the selection starts on, all its wrapped rows, without surrounding blanks), **Select all
  on screen** (the viewport; not the scrollback). The system's suggestions are not shown;
  Paste stays a key bar action. A separate "Copy and close" was considered and dropped:
  Copy closes.
- **Copy** writes the text to `UIPasteboard.general` as an ordinary copy (no expiry,
  Universal Clipboard: ADR 0014), ends selection mode and shows "Copied N characters", the
  OSC 52 toast. It is the user's own copy: **`clipboard_osc52` does not apply** (that
  setting is about what a remote program may put on the clipboard).
- **⌘C** on a hardware keyboard copies the selection.
- **Text rules:** stream selection, not a rectangle; soft-wrapped rows join without a line
  break, every other row end is `\n`; blanks at the end of a row are dropped; wide
  characters and grapheme clusters are taken whole (an end on the right half of a wide
  character moves to its left half; the highlight covers both).
- The selected text is terminal content: never logged, never shown outside the terminal.

### Leaving
Copy; a tap outside; anything that sends bytes other than scrolling (typing, a key bar key,
paste, dictation: the input goes out as always and the selection ends; a sticky-modifier tap
alone does not); another session coming on screen; a reconnect's fresh engine; and the
engine dropping the selection (resize, screen switch, text gone).

### Rendering
- A translucent **highlight layer** above the row layers and the cursor, one rectangle per
  selected row (rows in between over the full width), and two handle layers above it. Rows
  are never rasterised for a selection and the row cache stays valid. Geometry is recomputed
  only when the selection or the grid changed (compared after each drawn frame and after
  each selection operation).
- **Colour:** the theme's new optional `selection` colour at 45 % opacity; without one a
  blue chosen by the background's luminance (`#3d8bff` at 30 % on dark themes, `#0a64e6` at
  22 % on light ones). A layer over text pulls text and background towards one colour, so
  the opacity is a compromise; a test checks every bundled theme for highlight-vs-background
  contrast ≥ 1.3 and selected-text contrast ≥ 4.5 or ≥ 60 % of the theme's own (Solarized
  starts below 5). Presets do not set `selection`, so existing files and the golden default
  stay byte-identical.

### Accessibility
With VoiceOver the terminal is one element and drags do not reach it. It gets two custom
actions instead: **Copy visible text** and **Copy last line** (the last line with text at or
above the cursor, wrapped rows joined).

## Consequences
- `docs/history/PLAN.md`: text selection moved out of the non-goals into M7.
- `[[themes]]` gained `selection` (additive, validated, written only when set; schema stays
  v1). The theme editor has "Own selection colour".
- `canPerformAction` now answers `copy:` (true with a selection).
- An engine with a selection holds five tracked references for its lifetime.
- Device-unverified: everything in `TerminalView+Selection.swift` and `SelectionOverlay.swift`
  (MANUAL_TESTS "Text selection and copy"). Most uncertain: whether a touch that dismisses
  the edit menu also reaches the terminal (if not, leaving by "tap outside" takes two taps);
  the feel of the handle targets next to scrolling; the menu's position while the text
  scrolls.
