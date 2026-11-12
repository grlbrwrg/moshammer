# 0007 — Renderer: keep CoreText

Date: 2026-11-10

## Context
M1 built a CoreText renderer over libghostty-vt: one layer per row with row images cached by content hash, glyph batches drawn with `CTFontDrawGlyphs`, procedural box drawing, redraw only on change.

## Observed on device (the maintainer, iPhone on iOS 27)
- SSH to the test container and to the dev box with the app-generated Keychain key: works.
- Zellij and general use: "everything works", no stutter.
- `seq 1 200000`: about 50 redrawn frames per second at 60 display-link ticks per second.
- The display link ran at 60 Hz, not 120 Hz; cause not investigated (device without ProMotion, or Low Power Mode).

- Emoji render correctly, Zellij frames look right, and Claude Code streams without stutter.
- Open issues: finger scrolling is not smooth, and the cursor is sometimes not at the end of the text (cause not yet identified).

Not yet reported: frame time (ms/frame), `late` ticks, battery over 10 minutes.

## Decision
Keep the CoreText renderer. No Metal renderer for v1 unless later measurements show dropped frames or battery problems.

## Consequences
- Rendering work continues in CoreText: themes, fonts, cursor blink, selection.
- Revisit if 120 Hz devices show `late` ticks under load.
