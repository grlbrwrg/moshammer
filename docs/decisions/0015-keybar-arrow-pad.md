# 0015 — Key bar: one arrow pad button instead of four arrow keys

Date: 2026-11-10

## Context
The four arrow buttons took a third of the first key bar page on a portrait phone. The maintainer asked
for one d-pad button that "spawns" them.

## Decisions
- **Config:** a new unit action `"dpad"` (`{ label = "Arrows", symbol = "dpad", action = "dpad" }`),
  additive, schema stays v1. It always means ↑ ← ↓ → and is valid only as the action of a key
  bar button; in a gesture, a sequence, a scroll key or `[zellij_actions]` it is a validation
  error. The "Claude Code + Zellij" preset has it in place of the first arrow. Existing files
  are not migrated; "Plain shell" keeps its arrows.
- **No new runtime action.** `TerminalAction` is unchanged. `SessionKit.KeyBarItem` gets
  `padKeys`: for the pad button four ordinary key items with the plain arrow `KeyEvent`s
  (`action` is `nil` for the button itself). The pad's keys go through `KeyBarView.onAction` →
  `InputController` like every bar key, so sticky modifiers, application cursor mode, repeat and
  haptics are those of the old arrow buttons (tested against the real engine).
- **Shape:** an inverted T (↑ above ← ↓ →), 48 × 44 pt keys. A cross would be three rows and
  cover more of the terminal. Where even two rows do not fit above the bar (landscape with the
  keyboard up) the keys form one row, ← ↑ ↓ →. Geometry, clamping to the side insets and slide
  hit-testing are pure (`SessionKit.ArrowPadLayout`).
- **Behaviour:** a tap toggles the pad; it stays open across presses and closes when the button
  is tapped again, the key page or the bar's content changes, the session on screen changes or
  the terminal goes away. It stays open when the keyboard shows or hides (the bar is always
  there, ADR 0009) and moves with the bar. Pad keys fire on touch **down** and repeat while
  held: nothing scrolls on the pad, so there is no reason to wait for the release.
- **Press-and-slide:** a finger that goes down on the button and moves up (≥ 12 pt, more up than
  sideways) opens the pad; released over an arrow, that arrow is sent once and the pad closes;
  released beside the keys, nothing is sent and the pad stays. For this the bar's scroll view
  refuses its pan for an upward drag that began on the pad button (the page only scrolls
  sideways, so no scroll is lost); a sideways drag from the button scrolls as before.
- **Where it lives:** `ArrowPadView` is a subview of the terminal view controller's view
  (`KeyBarView.padHost`), tied to the bar's top by a constraint, so it follows the keyboard
  layout guide and rotation and never changes the terminal's size. It takes touches only on its
  backing; everything else, the two free corners beside ↑ included, reaches the terminal. The settings preview has no host, so the button shows there and does nothing.

## Consequences
- The pad covers up to 162 × 102 pt of the terminal's last rows while open.
- `KeyBarItem.action` is optional; the pad button is the only item without one.
- Device-unverified: everything in `KeyBarView`'s arrow pad part; see MANUAL_TESTS
  "Key bar — d-pad".
