# 0009 — M3/M4 app choices: key bar docking, touch handling, links, paste

Date: 2026-11-10

## Context
M3/M4 put the configurable key bar, gestures, scroll modes and links into the app. PLAN M3 words the
key bar as "`inputAccessoryView` … always visible when the keyboard is up, also shown when the
keyboard is hidden". None of this can be tried on a simulator (Linux + xtool), so the choices favour
few moving parts.

## Decisions
- **Key bar is a docked view, not an `inputAccessoryView`.** One `KeyBarView` is pinned with its
  button row directly above `view.keyboardLayoutGuide.topAnchor`; the terminal's bottom is the bar's
  top. The guide is the keyboard's top while it is up and the bottom safe-area edge while it is
  down, and UIKit animates it with the keyboard and through rotation. An accessory view only exists
  while the keyboard is up, so "also when hidden" would need a second, docked copy plus show/hide
  bookkeeping on keyboard notifications — two states to keep in sync and a visible hand-over during
  the animation. The behaviour PLAN asks for is met; the mechanism differs. The bar's background
  runs to the bottom screen edge (behind the keyboard or the home indicator). Button row: 48 pt,
  44 pt in landscape.
- **Pages switch with a button, pages scroll sideways.** A `1/2` button at the right edge cycles
  pages; a horizontal drag always scrolls the current page. Paging by swipe would compete with
  that scroll. Next to it sits the fixed show/hide-keyboard button.
- **Keys fire on touch up inside,** not touch down (M1 fired on touch down). With a scrolling page
  the scroll view must see whether a touch becomes a drag; firing on touch down would type a key at
  the start of every scroll. Arrow/Backspace/Delete/Page keys repeat after 0.4 s every 0.06 s.
- **Button labels:** `label` text, plus an optional `symbol = "sf.symbol.name"` (additive, schema
  stays v1). Nothing is inferred from the action: what the file says is what shows. The preset uses
  symbols for Paste and Mic.
- **Gestures from raw touches.** `TerminalView` overrides `touchesBegan/Moved/Ended/Cancelled`,
  `SessionKit.TouchTracker` turns them into `TouchSample`s, and `TerminalCore.GestureRecognizer`
  classifies them. No `UIGestureRecognizer` subclass and no recogniser dependencies; the only UIKit
  recogniser left is the three-finger HUD tap (with `delaysTouchesEnded = false`). Long press and
  the delayed single tap are driven by a timer on `nextDeadline`. A single tap waits for a second
  tap only when the gesture map has a `double_tap` action.
- **Tap:** a link under the finger opens; otherwise the map's `tap` action; without one the keyboard
  comes up. **Long press:** link menu on a link, otherwise the map's action.
- **System edge gestures:** deferred at the top edge in landscape only (there the terminal touches
  the edge and a scroll drag would pull down Notification Centre). Not in portrait, not at the
  bottom: the home gesture must stay a single swipe.
- **Scrollback:** user input (anything that sends bytes, other than scrolling itself) jumps back to
  the live screen; output does not. A "↓ n lines" chip shows while scrolled up and jumps on tap.
- **Links** (`SessionKit.LinkOpenPolicy`): only `http`/`https` (per `app.link_open_mode`) and
  `mailto` (system) are ever opened. Everything else, and URLs with spaces, control or invisible
  format characters, is refused with a Copy option. An OSC 8 link opens directly only when its
  on-screen text is its target; otherwise an alert shows the real URL first. Detected links open
  directly. Copy mode copies without asking.
- **Paste** is implemented now (M7's paste half): the pasteboard is read only on the paste action;
  multi-line or unsafe text asks first when `paste_confirm_multiline` is on; the alert shows sizes,
  never content.
- **Theme:** the profile theme's colours (default fg/bg/cursor and the 16-colour palette, extended
  with the xterm cube) and font size are applied; the font family is still the options-menu choice
  (bundled fonts are M9).

## Consequences
- `inputAccessoryView` is no longer used; `KeyBarView` must stay a child of the terminal's view
  controller. If the keyboard layout guide misbehaves on some iOS version, the fallback is the
  two-copies design.
- Opening a link in the system browser sends the app to the background, which (until M5) closes
  the SSH connection. `in_app` (default) does not.
- Voice, session switching and the session picker show a "later build" toast (M5/M8).
