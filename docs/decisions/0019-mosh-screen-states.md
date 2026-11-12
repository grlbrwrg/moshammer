# 0019 — Mosh: our own copies of recent host states

Date: 2026-11-11

## Context
The server builds every frame as a diff from a state it believes the client holds (the
newest one it saw acknowledged, or one it sent after that) to its newest state. MoshKit's
receiver held one state, the one the terminal engine shows, and could only use a diff whose
base was that state (plus diffs that extend byte for byte what the engine got, rule S-13).
On a link whose round trip is longer than the server's frame interval the base is always
two frames back, so every second frame of continuous output was dropped: an update every
45 ms at 20 ms one-way delay where the stock client shows one every 22 ms, every 124 ms at
60 ms (stock: 62 ms). `docs/mosh.md`, "Latency", had the numbers.

The stock design (USENIX paper) keeps the client's copies of several recent states, applies
a diff to the copy of its base, and renders the newest state. Local echo prediction, the
next task, needs the same thing: the client's own framebuffer of the confirmed state.

## Options looked at

**(a) Hold states as terminal engines** (libghostty-vt). The engine has no clone call, but
`ghostty_snapshot_encode` / `ghostty_snapshot_decoder_decode` make one: measured on the dev
box with scrollback off, 84×40 with colored text: snapshot 35 KiB, encode 25 µs, decode into
a new terminal 137 µs; 200×60: 127 KiB, 129 µs + 325 µs; 16 kept clones about 1.3 and
2.8 MiB. Cost is no obstacle. What is: the screen a diff produces then exists in *another*
engine than the one the UI shows. Either the UI's engine is swapped per frame (selection is
grid references inside an engine, ADR 0016; scrollback, viewport position, the render
state's dirty tracking, title and clipboard events and query replies all live in it and
would have to be moved, re-anchored or silenced per frame), or a diff between two engines'
screens is computed and fed to the long-lived one, which needs a framebuffer differ over
the engine's cell API anyway. And MoshKit (must not import TerminalCore) would have to hand
diffs with state numbers to SessionKit and take "which states I hold" back, with the
acknowledgement decision, which the sans-IO core makes synchronously, depending on glue
outside it.

**(b) Hold states as bytes.** Is there an exact way to get the diff M→N from the diffs A→M
and A→N without interpreting them? Only when the second begins with the first (rule S-13).
In general no: a diff that scrolls (`ESC[1;24r ESC[24;1H LF LF ESC[r`, rule D-3) scrolls
again when fed to a screen that has already moved, and a cell that M changed and N changed
back is not in A→N at all. `MoshScreenEngineTests.aDiffForAnEarlierStateCannotBeFedToTheEngineAsItIs`
shows the first with the server's own bytes; in the cadence benchmark not one of the frames
of continuous output extends the one before ("continued 0").

**(c) Change when we acknowledge.** We already acknowledge at once. The base lags because
the acknowledgement needs half a round trip while the server sends every half round trip;
with one state, using frame k makes frame k+1 (built on k−1) unusable whatever is
acknowledged when. "MoshKit before" in the benchmark is this option: 48–58 % of the frames
at 20 and 60 ms delay.

**(d) Hold states as our own screen model in MoshKit** (chosen). A small terminal emulator
for exactly what stock mosh-server writes into diffs, and a differ between two screens.

## Decision
- `MoshKit/Screen`: `HostScreen` (cells, cursor, pending wrap, rendition, scroll region,
  modes, titles, clipboard, bell count; rows are copy-on-write), `HostScreen.apply` (the
  emulator for the repertoire of rule D-1: observed, 2026-11-11, about 20 sequence shapes),
  `HostScreenDiff` (bytes from one screen to another, in the same repertoire),
  `CharacterWidth` (cells per character as the server counts, rule D-5).
- `MoshCore` holds copies of the states the engine went through, newest last. A diff whose
  base is the state the engine shows goes to the engine **unchanged, as before** (and is
  applied to our copy as well). A diff whose base is another held state is applied to the
  copy of that base, and the engine gets **our** diff from the copy of what it shows to the
  result (rule S-17). Everything else is dropped as before.
- States are released when the server says it will not build on them again (the throwaway
  number of its instructions, rule S-18), and capped at 16 states / 400 000 cells (never
  fewer than 2). Measured need: the base is 2 states behind and 4 are held at 20 and 60 ms
  delay (the server sends a frame per half round trip, so this does not grow with the
  delay); up to 5 behind in the unit tests' networks with loss and reordering.
- Anything outside the repertoire turns the model off (`hostDiffsNotModelled`) until the
  next repaint, which is self-contained (rule S-9): the receiver is then exactly the old
  one. A resumed process starts without a model and gets one with its repaint.
- The app's engine stays the only engine. Nothing outside MoshKit changed: the transport
  still delivers bytes, SSH is untouched, selection, links, scrollback and events work as
  they did because the engine sees the same kind of bytes as before.
- The width table is generated from the Unicode Character Database 16.0 (`EastAsianWidth`,
  general categories; Unicode License v3, already accepted for `uucode`) with Python's
  `unicodedata`; it is data in `CharacterWidth.swift`, not a dependency.

## Why a model of our own and not the engine
- **One engine, events once.** Bell, title and clipboard are part of a state. The server
  repeats them in every diff built on a state before them; applied to copies they are
  state, and the differ writes them when two states differ in them. The engine hears each
  once. No second engine exists that could answer a query or ring.
- **Deterministic and testable in MoshKit.** The core stays sans-IO; the receiver tests
  script loss, duplication and reordering with real screens (`HeldScreenTests`).
- **Exactness is checked, not assumed.** The differ writes into a working copy with the
  same emulator and reads cursor and cells back from it, so `old.apply(diff(old, new))`
  equals `new` by construction of the bookkeeping and by test for the painting (random
  screen pairs). Against the engine: `MoshScreenEngineTests` feeds one engine the whole
  output and another one a mix of server bytes and our diffs and compares every cell,
  attribute, wrap mark, the cursor, modes and title. Against the server:
  `MoshInteropTests` compare our copy with what `TestScreen` makes of the output.
- **A fault degrades, it does not corrupt.** Unknown bytes from the server turn the model
  off (the old receiver). The differ's bytes are checked against the target with our own
  emulator before they go out; a miss sends a repaint instead (`hostDiffsRepainted`, 0 in
  all tests).
- **It is what prediction needs**: see `docs/mosh.md`, "Prediction" (built since: ADR 0020).
- **Cheap.** `docs/mosh.md`, "Cost": 36 µs for a frame of scrolling output at 84 × 40,
  0.7 ms in the worst case measured (every cell of 200 × 60 repainted), release build.

## Costs and risks
- About 800 lines of emulator and differ that must agree with the engine on the server's
  repertoire. A disagreement would show as wrong cells after a rebased frame until the
  server touches them again; a repaint (any size change) cleans up. The property tests are
  the guard.
- Known not to be exact: the empty cell a wide character leaves at the end of a row when
  it does not fit. The engine keeps more about that cell than our copy does (its kind
  changes when the character is replaced later, and erasing treats it accordingly), so
  after one of our diffs its background can differ from what the server's bytes would
  have left. One cell at the right margin, until the row is painted again; the engine
  tests leave the background of an empty last cell out of the comparison for this reason.
- The repertoire is observed from mosh-server 1.4.0. Another version that writes something
  else turns the model off (behaviour as before), it does not corrupt the screen.
- A rebased frame with scrolled output scrolls the engine by what our differ finds (the top
  of the new screen equal to the old screen moved up). Rows that scrolled through between
  two frames that reached us are in neither screen: local scrollback under Mosh stays as
  patchy as it was (`docs/mosh.md`).
- Bells: a state reached by two routes rings once. Two bells that fall between the same
  two states we hold ring once, as in the server's own diffs (rule D-4).
- Memory: at most 16 screens; rows are shared between copies (a frame that changes 3 rows
  allocates 3 rows).

## Not done
- Prediction (the follow-up; done in ADR 0020). `MoshCore.confirmedScreen`, `echoAcknowledged`,
  `upcomingInputState` and `MoshSession.screenStatus` are the hooks.
- Feeding the engine only our diffs (dropping the pass-through of server bytes). It would
  make the engine's state a pure function of our model, which prediction's overlay may
  want; today the pass-through keeps every frame that was fine before byte-identical.
