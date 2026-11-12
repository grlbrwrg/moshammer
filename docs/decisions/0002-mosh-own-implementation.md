# 0002 — Mosh: own Swift implementation from permissive sources

Date: 2026-11-10

## Context
The maintainer preferred building on a permissive reimplementation if a credible one exists. A survey of about 25 projects found none that is pure Swift, builds on Linux, is permissively licensed and convincingly independent of GPL mosh. Several MIT-labelled projects are translations of upstream code (TraversioMosh, rootshell, termish, gosh) and must not be used.

## Decision
- Write MoshKit ourselves in Swift.
- Allowed sources: the USENIX ATC 2012 Mosh paper, `wandcs/mosh-client-rs` `docs/protocol-contract.md` (MIT/Apache, derived black-box), RFC 7253, and our own captures against stock mosh-server 1.4.
- Design references only (no copying): `fcoury/hoshi`, `wandcs/mosh-client-rs`.
- Never open GPL mosh or Blink sources, nor the rejected translations above.
- AES-OCB3: own implementation over swift-crypto `CryptoExtras` AES, validated with RFC 7253 vectors.
- Log the source of every wire rule in `docs/mosh-provenance.md`.

## Consequences
- No Rust or C++ in the build; interop tests against mosh-server in the test container are the oracle.
- The "independent" status of the reference projects is self-declared, so they stay references, not dependencies.
