# 0006 — Config: own TOML writer, per-table unknown keys

Date: 2026-11-10

## Context
ADR 0004 planned to encode with swift-toml's `TOMLEncoder`. It writes every nested table as a section, so key bar actions would become `[keybars.pages.buttons.action]` headers instead of hand-editable inline tables like `{ key = "esc" }`.

## Decision
- Parse with swift-toml; write with our own small canonical writer (sorted keys, inline actions and buttons, wrapped long arrays). Round-trip and golden tests guard it.
- Unknown keys are kept on each typed table (`extra`) rather than merged from the raw document, so reordering or deleting entries needs no index matching.
- Unknown keys are warnings, not errors.

## Consequences
- We own TOML string escaping and formatting; the golden fixture `Tests/MoshammerConfigTests/Fixtures/default-config.toml` is the reference.
- Comments are still lost on save (ADR 0004).
