# 0010 — M5/M7: live sessions, lifecycle, reconnect, OSC 52

Date: 2026-11-10

## Context
Until M4 there was one session, the terminal replaced the home screen while it was open, and the
app closed the SSH connection when it went to the background. M5 asks for several live sessions
that survive the app being backgrounded; M7's remaining half is OSC 52 set-clipboard. iOS gives
this kind of app no long-running background execution, and we do not try to get any (no audio,
location or VoIP tricks). The design is: **die quietly, come back fast.** None of the UI can be
tried on Linux.

## Structure
- **`SessionKit` (pure, tested on Linux)**
  - `SessionList`: order, active session, next/prev/index switching, last-activity times,
    output/bell badges, reconnect order.
  - `ReconnectMachine`: one session's phase (`connecting`, `connected`, `reconnecting`, `waiting`,
    `offline`, `needsUser`, `ended`) and the effects to perform; time is passed in.
  - `SessionRuntime`: performs those effects for one session (builds connections through a
    `SessionConnectionFactory`, backoff timer, liveness probe) and keeps the connection on screen.
    Tested with scripted transports and against the docker server.
  - `NetworkPathTracker`: debounces path updates into `offline` / `online`.
  - `ZellijSessions`: list command, parser, name check, quoting.
  - `ClipboardGate`: OSC 52 policy, limits, coalescing.
  - `SessionRestoreStore`: which sessions to reopen after iOS ended the app.
- **`MoshammerApp`**: `SessionManager` (the `SessionModel`s, lifecycle notifications,
  `NWPathMonitor`, background task, restore file, Zellij listing), `SessionModel` (prompts,
  passwords, clipboard, per-session view options), one `TerminalViewController` for all sessions.

## Decisions

### Sessions and switching
- **One terminal view, rebound.** There is a single `TerminalView` + key bar. Switching detaches it
  from one session's engine and attaches it to another's with a fresh render state (full redraw).
  So only the visible session renders; the display link never sees the others, whose engines keep
  being fed off the main thread. The view stays first responder, so the keyboard does not move.
  Per session: engine (with scrollback and viewport position), transport, pump, input controller
  (sticky modifiers), scroll mode, font, HUD flag, connection phase.
- **Order** is the order of opening and never changes; "session 2" stays session 2 until a session
  before it closes. `switch_session` next/prev wrap around; an index is 1-based.
- **Switcher = a drawer** (sheet with medium/large detents) rather than a permanent strip: a strip
  costs a terminal row on a phone all the time. It lists the sessions (dot + state word, last
  activity, badges) and "New session" (profiles, each with its Zellij sessions). Reachable from
  ⋯ › Sessions…, the key bar's `open_session_picker`, any gesture mapped to it, and as "Live
  sessions" above the hosts on the home screen. The ⋯ menu also lists the other sessions for a
  one-tap switch, and its button carries a dot when a session that is not on screen has news.
  A switch by key or gesture shows a toast, "2/3 · Dev box".
- **Badges:** output or a bell in a session that is not on screen (another session is, the home
  screen is, or the lock cover is). No sound. Cleared when the session is shown. Output in the
  first 3 s after a (re)connect does not count (Zellij repainting). A background session is
  checked for output at most once a second.
- **Tapping a profile that has a live session** asks: **Switch to it** (first, the default) or
  **Open another**. A second session of the same profile is legitimate (two clients on one Zellij
  session, or another Zellij session via the picker). "New session" in the drawer opens another
  one without asking.
- **Closing** (⋯ › Close session, swipe in a list) removes the session; its neighbour (the one
  before it, else after it) comes on screen, and after the last one the home screen. A session
  whose **remote program ended** (exit status known: `exit`, Zellij detach/quit) stays in the list
  as "Ended" with its last screen and a card: Reopen / Close. It is never reconnected by itself.
- **Hosts** (⋯ or the drawer) returns to the home screen with the sessions still running.
- **Config edits:** live sessions keep the profile, key bar and theme they were opened with. The
  file is re-read when the home screen is shown (not while the terminal is).
  *(Replaced on 2026-11-11: open sessions follow the config, and the file is re-read with the
  terminal on screen too; ADR 0013, "Changes".)*

### Zellij session picker
- `zellij list-sessions -n` over an exec channel on a connection of its own, with the profile's
  key or password, wrapped in a login shell like startup commands. Format checked against
  **Zellij 0.45.1** on the test server and a desktop install; see `ZellijSessions`. "No active
  zellij sessions found." (stderr, exit 1) is an empty list; exit 127 is "zellij not found".
- Attach = `zellij attach '<name>'`, create = `zellij attach -c '<name>'`, as the startup command
  **of that session only**; the profile is not changed. Names are single-quoted; refused are
  control characters, `/` (Zellij refuses it), a leading `-` (read as an option; with `--`
  Zellij 0.45 silently creates a randomly named session) and names over 64 bytes (socket path).
- An unknown host key is not trusted from the picker (open a session once first). A missing
  password is asked for in the picker and kept in memory.

### Lifecycle (replaces "close on background" from M1)
- **Background:** nothing is closed. A background task of at most 2 s lets queued writes go out.
  Each session's machine is told; it attempts nothing until the app returns. The set of sessions
  (profile id, per-session startup command, switcher label, active one, grid size) is written to
  `Application Support/sessions.json`. No secrets in it.
- **Foreground:** every session, the active one first: one that still looks connected is
  **probed** (one `keepalive@openssh.com` request, 3 s deadline; new additive Transport API); a
  dead one reconnects. This starts on `willEnterForeground`, before the lock is answered.
  *(Changed on 2026-11-11: after a pause of 20 s or more a new connection races the probe,
  sessions reconnect in parallel with the active one first, and nothing is shown for
  400 ms; see "Changes".)*
- **Backoff:** attempt 1 at once, then after 1, 2, 5, 10, 20, 30, 30… s; after 10 failed attempts
  in a row the session waits for the user ("Offline — tap to retry"). A connection only resets
  the count after holding 10 s, so a startup command that dies at once cannot spin. A return to
  the foreground or a network change starts a given-up session again.
- **A reconnect is a new connection with a fresh engine.** The old engine stays on screen, dimmed,
  under a state chip ("Reconnecting…", "Offline — retry in 5 s", "Offline — waiting for
  network", "Authentication needed") until the new connection is up; then the new engine replaces
  it and Zellij repaints. No stale modes can leak into the new session. Cost: the local scrollback
  of a plain-shell session is gone after a reconnect (Zellij keeps its own).
- **Plain shell** (no startup command): the reconnect is a new shell; the chip says "New shell —
  the previous one ended" once per session, for 8 s.
- **Never retried automatically:** authentication failures, host key mismatch (hard fail, the
  blocking screen as always), an unknown or declined host key, an unusable key, protocol errors,
  and the *first* connection of a session (a wrong port should say so).
- **Remote close without exit status** (sshd or the program killed) counts as a lost connection.
- **The lock and prompts:** automatic attempts never show a prompt. A password that is neither in
  memory nor saved, or an unknown host key, fails the attempt and the session shows
  "Authentication needed" / "Host key not confirmed"; the prompt only appears after the user taps
  (Sign in / Retry), which cannot happen under the lock cover. Lock semantics are unchanged (M2).
- **Passwords typed but not saved** are kept in memory per profile for the life of the process
  (`SessionSecrets`), reused by reconnects and by further sessions of that profile, and dropped
  when the server rejects them.
- **Network:** `NWPathMonitor` → `NetworkPathTracker` (0.7 s settle time). No network: sessions
  that lose their connection show "Offline — waiting for network" and do not retry. A usable path
  after any change (back, another interface, a flap): connected sessions are probed, waiting ones
  retry now, with the backoff starting over.
- **App ended by iOS while suspended:** the next launch reopens the sessions from
  `sessions.json`, connecting without prompts. This also happens after the user swipes the app
  away (iOS does not tell the two apart); close sessions first to start empty.

### Clipboard (OSC 52 set; reads are never honoured)
- Only the engine's `.clipboardWrite` event is used. Read requests produce no event and no reply
  (engine test, pump test, and through Zellij in the interop test).
- Accepted: non-empty valid UTF-8 without NUL, at most 1 MiB decoded; nothing is stripped. Clear
  requests (empty payload) are ignored. The engine's Kitty clipboard buffer limit is set to 1 MiB
  too (it was 64 MiB); libghostty bounds OSC 52 itself by its escape sequence limit.
- `allow`: written at once, also from a session that is not on screen (the user trusted the
  host); toast "Copied N characters" for the visible session. **No preview** of the text.
- `ask`: a card over the terminal (not an alert: the keyboard and the terminal keep working):
  "<host> wants to copy N characters to the clipboard." — Deny / Always for this host / Allow
  once. A newer request **replaces** the waiting one (latest wins), so prompts cannot stack.
  "Always" sets `clipboard_osc52 = "allow"` for the profile in `config.toml` and in every live
  session of it.
- `ask` from a session that is not on screen, or while the lock covers the app: the request is
  **held** (latest wins, clipboard symbol in the switcher) and the card appears when the session is
  next shown; held requests older than 10 minutes are dropped.
- `deny`: ignored; one toast per session.

## Consequences
- **Memory per session** (measured on Linux, libghostty-vt, 60 columns): about 0.35 MB for an
  engine with an empty scrollback, about 5 MB with the 10 000-line scrollback full. Under Zellij
  the scrollback stays empty (alternate screen). Plus one SSH connection (NIO buffers, 2 MiB
  receive window at most). During a reconnect two engines exist briefly. The renderer's row cache
  exists once, for the visible session. There is no cap on the number of sessions.
- Transport gained `LivenessProbing` / `SSHConnection.probe(timeout:)`; the pump reports bell and
  clipboard events; `GhosttyTerminalEngine` takes `clipboardWriteMaxBytes`.
- **Extension points for Mosh (M6 app side):** `SessionTransportRegistry` maps a profile's
  `transport` kind to a `SessionTransportProvider` (builds the `TerminalTransport` of an attempt
  and names its `ResumeStrategy`). SSH is `.reconnect`. Mosh registers a provider with
  `.resumeInPlace`; what is still missing for it is listed in the M5 report (the runtime must not
  replace a resumable transport on probe failure or path change, but tell it to roam, and the
  restore record needs a reference to the Keychain snapshot).
- Not verifiable on Linux: everything in `MoshammerApp` (switching feel, sheet and keyboard
  interplay, what iOS does to sockets across suspension, `NWPathMonitor` behaviour with Tailscale).
  `docs/MANUAL_TESTS.md` "M5/M7" covers it.

## Changes

### 2026-11-11 — SSH sessions wake up without waiting for the probe
On return to the foreground every connected SSH session was probed with a 3 s deadline and
only then reconnected. iOS suspends the app, and after anything but a short pause the TCP
connection is usually dead without a word (a NAT forgot it, the socket was reclaimed), so
the probe burnt its full deadline before the reconnect even started.

**Measured** (`SSHWakeLatencyBenchmark`, gated by `MOSHAMMER_INTEROP=1`): one session with
Zellij through `SessionRuntime` and real `SSHTransport`s (Ed25519 key from a key store, TOFU
known-hosts file, as the app does it), the docker server behind a TCP relay that plays the
phone's network, `tc netem` delay in the container, the time away a 60 s jump of the
runtime's clock. Milliseconds after the wake-up, median of 3; "usable" = the new engine shows
the repainted Zellij screen (alive: a key typed at the wake is echoed).

| One-way delay | Case | Before: old connection given up | Before: usable | After: given up | After: usable | Key typed 100 ms after the wake (before / after) |
|---|---|---|---|---|---|---|
| 0 ms | alive | – (answers in 2) | 0 | – (answers in 2) | 0 | echoed after 17 / 19 |
| 0 ms | reset | 2 | 244 | 2 | 241 | lost / echoed after 157 |
| 0 ms | silent | 3001 | 3259 | 61 | 244 | lost / 159 |
| 20 ms | alive | – (42) | 0 | – (42) | 0 | 57 / 57 |
| 20 ms | reset | 2 | 534 | 1 | 525 | lost / 479 |
| 20 ms | silent | 3000 | 3526 | 271 | 510 | lost / 466 |
| 60 ms | alive | – (122) | 0 | – (122) | 0 | 138 / 158 |
| 60 ms | reset | 2 | 1099 | 1 | 1085 | lost / 1123 |
| 60 ms | silent | 3001 | 4103 | 671 | 1093 | lost / 1125 |

"reset": the relay answers the probe with a reset at once (it sits next to the client; on a
phone the reset comes a round trip later, which the race now also overlaps). "silent": the
relay drops everything, which is what a phone sees after a NAT forgot the flow. Before, the
fresh engine was put on screen when the channel was up and stayed **blank for about 100 ms**
until Zellij's repaint arrived (60 ms: swap 989, first output 1085). Server leftovers after
the alive case (sshd sessions, Zellij clients): none in 9 runs.

Where the remaining time goes (60 ms one way, silent): TCP + key exchange 410 (≈ 3.5 round
trips), authentication 260 (≈ 2), session channel + pty + `exec` 260 (2), Zellij's client
starting on the server 100 (independent of the link), first frame complete 60 (the quiet
time below). The key and known-hosts lookups took 1 ms (in memory here; Keychain and Secure
Enclave on the phone are not measurable on Linux).

**Decisions**
- **Pause detection.** `SuspensionDetector` (SessionKit): the app marks "running" on the way
  to the background and once a second while it still runs there; on return the gap to
  `ContinuousClock.now` (which keeps counting while suspended) is the pause, handed to every
  session (`SessionRuntime.foregrounded(pausedFor:priority:)`).
- **Race after a real pause.** After a pause of `ReconnectPolicy.raceAfterPause` (20 s) or
  more, a connected SSH session does not wait for its probe: a new connection is started at
  once (`ReconnectMachine.Effect.preconnect`) and races the probe of the old one. 20 s:
  below it a connection has practically always survived (NATs keep idle TCP flows for
  minutes to hours, RFC 5382 asks for two hours; sshd drops silent clients only after a
  multiple of `ClientAliveInterval`; our keepalive is 30 s); above it the phone mostly comes
  back to a dead one. After a shorter pause the probe goes alone and the new connection only
  starts if it has no answer after `preconnectDelay` (500 ms; a live connection answers in a
  round trip). After a network change the race starts at once.
- **Whoever proves itself first.** Probe answers → the new connection is closed, nothing
  changes on screen. The new connection is signed in first, or the probe fails or times out
  (3 s) → the old one is given up and the reconnect takes the new one over. Both fail → the
  ordinary backoff (the failed new connection was attempt 1).
- **The speculative connection never starts anything on the server.** `SSHTransport.prepare()`
  (new, additive; `PreparableTransport`) connects and authenticates and then holds: no pty,
  no `exec`, so no startup command, no Zellij client. Only when it wins does `connect()`
  continue with the session. A held signed-in connection costs one sshd process and our
  30 s keepalive; it is closed when the probe answers, when the app goes to the background,
  and when anything else replaces it. In practice it is never held: it wins the moment it is
  signed in. Not used for Mosh (the remote session survives; `rebind` as before) nor for a
  Mosh session's SSH fallback (its transport cannot be prepared without its session).
- **An automatic attempt under way across a long pause starts over** (same attempt number):
  its handshake died with the suspension. SSH only; MoshKit gives its own handshake its time.
- **Parallel, the active one first.** All sessions are told at once; `ReconnectScheduler`
  lets at most 4 build connections at the same time, the session on screen first; the others
  wait until it is resolved (alive, or its new screen is shown, or it failed), at most 750 ms
  (so its handshake and Zellij's repaint do not share a slow link with screens nobody looks
  at). Probes take no slot. The backoff only applies after a failed attempt.
- **No waiting on the path monitor.** There never was a debounce on the foreground trigger
  (it runs on `willEnterForeground`), and sessions never waited for `NWPathMonitor`'s first
  report (until it says otherwise there is a network). New: a usable path after a settled
  "offline" is acted on at once (it waited 0.7 s), and a path change that was pending when the
  app was suspended settles again from the return (`NetworkPathTracker.wake`).
- **Connect timeout** of automatic reconnects 8 s (was 15 s; first connections keep 15 s), so
  a SYN into a network that just went away is retried sooner. `TCP_NODELAY` was already set on
  both socket paths; the keepalive is unchanged.
- **No chip within a grace.** `Snapshot.wakingSince` says since when a connection is being
  checked or replaced. For `SessionWake.grace` (400 ms) there is no chip and nothing is
  dimmed; then "Reconnecting…" (also while the old connection still counts as connected).
  At 0 ms delay every wake-up was resolved within the grace (0 of 9 chips); with 20 ms or more
  one way a dead connection takes longer than 400 ms, so the chip shows for the rest.
- **No blank screen at the swap.** The old screen stays until the new connection's program
  has painted its first screen (output, then 40 ms without any; at most 1.5 s), then the new
  engine replaces it. Zellij sends its repaint in one burst (chunks within 10 ms of each
  other at every delay measured) and has no synchronized-output brackets (checked: no
  `CSI ? 2026`), so a quiet time is the signal. Mosh connections swap as before.
- **Keys typed during the wake-up.** While the old connection is checked its input is held
  (`TerminalSessionPump.holdInput`); if it answers, the keys are written to it (a key typed
  before the answer waits at most a round trip). If it was dead, the keys typed **within the
  grace** (while nothing said "Reconnecting…") are written to the new connection once its
  first screen is shown, only when the session has a startup command that resumes (Zellij),
  at most 64 bytes, the first of them at most 2 s old, and never if they contained a timed
  key bar macro; otherwise they are dropped as a whole, never in part. A fresh plain shell
  never gets them. Judged safe enough: the keys land in the same Zellij pane the user typed
  them at, the same way they would have over a live connection or over Mosh (which also
  sends what is typed onto a screen that may be stale); the limits keep it to a few
  keystrokes typed in the first moment, not a command typed blind into "Reconnecting…".
  The residual risk: if the remote screen changed while the phone slept (an agent now asks
  a different question), the keys answer the new state, exactly as with a live connection.
- **Time suspended is not counted** by: the machine's "connection held 10 s" (shifted by the
  pause), a probe that ran across a suspension (ignored, the return probes again), the backoff
  timer (sleeps the time left on the runtime's clock; a waiting session retries on return
  anyway), the path tracker's settle time, the first-frame limit (measured from the swap).

**Connection sharing (not done).** Reusing one signed-in connection per host for several
sessions would skip TCP + key exchange + authentication (≈ 5.5 round trips, 670 ms at 60 ms
one way, 50 ms on a LAN) for the second and further sessions of a host. It would not help
the session on screen: after a wake-up the shared connection is as dead as the others, so
one full handshake is always needed, and the race already hides it behind the probe. The
gain is limited to background sessions being ready about 0.7 s earlier, which shows only if
the user switches within the first second; the cost is that one dead TCP connection takes
every session of the host with it. The bigger lever left is the handshake itself (sending
`KEXINIT` together with the version line saves a round trip; needs a change in the vendored
NIOSSH) and, on the phone, Keychain and Secure Enclave time, which only device measurements
can show.

**New API:** Transport `SSHConnectionConfig.trace` / `SSHConnectionMilestone`,
`PreparableTransport`, `SSHTransport.prepare()` / `isPrepared`; SessionKit
`ReconnectPolicy.raceAfterPause` / `preconnectDelay` / `.probeThenReconnect`,
`ReconnectMachine.Effect.preconnect`, `foregrounded(now:pausedFor:)`, `racesAfter(pause:)`,
`restartStuckAttempt(now:)`, `SessionWake`, `SessionPhase.looksDisconnected(wakingSince:now:)`,
`chip(…wakingSince:…)`, `SessionRuntime.Snapshot.wakingSince`, `foregrounded(pausedFor:priority:)`,
`scheduler:`, `ReconnectScheduler`, `SuspensionDetector`, `NetworkPathTracker.wake(now:)`,
`TerminalSessionPump.prepare()` / `canPrepare` / `holdInput` / `releaseHeldInput` /
`takeHeldInput` / `waitForFirstFrame`.

**Only on the phone:** what iOS does to the TCP socket of a suspended app (reclaimed at once,
or kept until a NAT forgets it), Keychain and Secure Enclave time per attempt, whether
`willEnterForeground` comes before or after the first network events, and how the chip and
the swap look. `docs/MANUAL_TESTS.md`, "SSH — waking from sleep".
