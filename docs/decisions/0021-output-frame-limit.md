# 0021 — Remote output is drawn at most 30 times a second

## Context
Since ADR 0019 the Mosh receiver shows every frame the server sends, about twice as many as
before on slow links, and over SSH streaming output was always drawn at the display's rate (up
to 120 Hz). Each frame rasterizes the changed rows on the CPU (ADR 0007). Text that scrolls past
cannot be read at that rate, so most of those frames cost battery and heat for nothing. A Metal
renderer would make such frames cheaper, but is a large rewrite and its gain is unmeasured.

## Decision
- `OutputFrameLimiter` (TerminalCore) spaces the frames in which remote output is drawn:
  `app.output_fps`, default 30, allowed 10…120, 120 = no limit. Additive key, written only when
  it is not 30; no schema bump. Settings › General › Output frame rate.
- Only frames that follow each other are spaced. The first frame after a quiet moment is drawn
  on the next display tick, so the echo of a typed key is not delayed.
- Anything done on the device (typing, scrolling, momentum, selecting, resizing: everything that
  calls `TerminalView.wake()`) lifts the limit for 250 ms, so local scrolling keeps the display's
  rate. Remote output wakes the view with `wake(local: false)`.
- The engine is not limited: bytes are parsed as they arrive, a skipped tick only draws later
  what the next one draws anyway.

## Consequences
- Streaming output costs at most 30 rasterized frames a second by default; whether that is
  noticeable in battery or heat is a device measurement (MANUAL_TESTS "Output frame rate").
- While output streams and the user does nothing, a change can show up to 33 ms later than
  before.
- Metal stays an option (ADR 0007) if the HUD's raster time shows it is needed.
