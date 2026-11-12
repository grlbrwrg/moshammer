# 0022 — Sizes are sent 100 ms apart, and a detour is shown to the remote side

## Context
`TerminalSessionPump.resize` resizes the engine at once and sends the size in queue order,
skipping sizes that were not sent yet. Two cases left a wrong screen in a Zellij session
(`ZellijMultiClientInteropTests`, 2–4 of 40 storms of resizes; three CI failures on 2026-11-11):

- Sizes sent within a few tens of milliseconds (37 → 22 → 30 → 37 rows). Zellij answered with
  nothing at all after the last one: for it the size had not changed.
- The UI returned to the sent size by way of sizes that were never sent. The pump then sent one
  row less and the size again, at once. With another client holding the session below our
  size, one row more or less changes nothing for Zellij, and again nothing was repainted.

In both the engine had been resized there and back locally, which cuts up the screen, and only
a repaint by the remote program puts it right.

## Decision
- Sizes go out at least `TerminalSessionPump.resizeSpacing` (100 ms) apart. Sizes that come
  faster are skipped as before; the latest one wins.
- When the UI is back at the sent size after sizes that were never sent, the smallest of those
  is sent first, then (100 ms later) the size itself: the remote side sees the change the
  engine made. This replaces the one-row nudge.

## Consequences
- 40 of 40 storms end with the right screen, twice (before: 36–38).
- A size that follows another within 100 ms reaches the remote side up to 100 ms later; a single
  keyboard show or hide is not delayed.
- A flick of the keyboard is seen by the other clients of a shared Zellij session as a short
  resize, where it used to be hidden from them (and left our screen wrong).
- A remote program that ignores two sizes 100 ms apart would still leave a wrong screen; none
  is known.
