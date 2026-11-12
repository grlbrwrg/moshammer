# 0011 — M6: Mosh in the app (provider, resume in place, snapshots, SSH fallback)

Date: 2026-11-10

## Context
MoshKit (ADR 0002, `docs/mosh.md`) is a complete client with `rebind`, `snapshot`, `resume`,
link status and typed errors. ADR 0010 left two extension points for it:
`SessionTransportRegistry` and `ResumeStrategy.resumeInPlace`, which the runtime carried but did
not act on. M6's app side has to make a profile with `transport = "mosh"` behave like Mosh
should on a phone: no reconnects when the app was away or the network changed, the same
session again after iOS ended the app, and SSH when UDP does not get through (PLAN risk
table). None of the UI can be tried on Linux, so as much as possible lives in `SessionKit`.

## Structure
- **`SessionKit` now depends on `MoshKit`.** New, all tested on Linux:
  - `ResumableTransport`: what the runtime needs from a transport whose remote session
    survives without the client (`isRoaming`, `rebind()`, `prepareForSuspension()`,
    `linkEvents`, `remoteEnd`, `fallback`, `continuedRemoteSession`).
  - `MoshSessionTransport`: the transport of **one attempt** of a Mosh profile's session. One
    `connect()` is: resume from the stored snapshot → else bootstrap → else SSH fallback. It
    also keeps the snapshot fresh and deletes it when the session is over. Its legs
    (`MoshSessionLegs`) are `MoshTransport` and `SSHTransport` in the app and scripted in tests.
  - `MoshSnapshotStore`: snapshots in secret storage, with leases (below).
  - `MoshSessionPolicy`: profile → `MoshServerConfig`, the fallback table, what a failed
    resume means, the stray-server command.
  - `SessionRuntime` / `ReconnectMachine`: roaming instead of probing, link state in the
    snapshot, `remoteSessionEnded`, `userRestart`, phase `remoteEnded`.
- **`MoshammerApp`**: `MoshSessionTransportProvider` (registered for `.mosh`),
  `SessionModel` (link, fallback, restart offer, snapshot key, scrollback hint),
  `SessionManager` (Keychain store, restore with the snapshot key, pruning), status views, the
  profile editor's Mosh section.

## Decisions

### Connecting
- **Same sign-in, same host key rules.** The bootstrap, the SSH fallback and the host check all
  use the profile's `SSHConnectionConfig` and the session's `TrustOnFirstUseVerifier`. A
  password typed for the bootstrap is offered again to the fallback within the same attempt
  (the server accepted it a moment ago); a cancelled prompt is not shown twice.
- **`MoshServerConfig` from `[profiles.mosh]`:** `server_command` → program, `udp_port_range` →
  `-p`, `locale` first, then `C.UTF-8` and `en_US.UTF-8`.
- **Startup command = argument vector through the login shell.** `mosh-server` executes an
  argument vector without a shell, so the command line (the profile's, or the Zellij picker's
  for one session) is one argument of
  `/bin/sh -c 'export COLORTERM=truecolor; exec "${SHELL:-/bin/sh}" -lc "$0"' '<command>'`.
  That is `SSHStartupCommand`'s behaviour over SSH: login-shell `PATH`, the session ends when
  the command ends. Without a startup command the login shell is started the same way
  (`$SHELL -l`) only to carry `COLORTERM`, which the SSH session requests too.
- **UDP target = the address SSH reached** (`SSHConnection.remoteAddress`, new and additive in
  Transport). Exact for names with several addresses and behind NAT; the second name resolution
  is only the fallback when the socket does not know its peer.
- **Zellij picker:** unchanged; it uses an SSH exec channel whatever the profile's transport.

### Resume in place (same process)
- A connection that `isRoaming` is **never torn down** because the app was in the background or
  the path changed. Where the machine asks for a liveness probe (return to the foreground, a
  usable path after a change), the runtime calls `rebind()` instead. Same engine, same
  scrollback, no chip.
- **Link status is not a phase.** The session stays `connected`; `Snapshot.link` says since
  when the server is silent. Keystrokes keep flowing (MoshKit queues them). The chip says
  "No contact for 12 s…" (or "No network — the session waits"); the screen is dimmed only
  after 15 s; after 30 s with a network a card offers **New session / Keep waiting**. Mosh
  itself never gives up (`silenceTimeout` stays `nil`): behind NAT nothing tells us that a
  server is gone, so the user decides.
- **Silence is counted from the return to the foreground.** After 10 minutes suspended the
  transport reports 10 minutes of silence before the first answer arrives; the runtime clamps
  that to the moment of return and the chip only appears after 2 s more. Expected on return:
  nothing visible at all.
- **The remote session is over** (`remoteEnd`), which the machine hears as
  `remoteSessionEnded`, not as a lost connection:
  - server gone (ICMP port unreachable, a silence timeout if one is set, a failed resume):
    with a startup command → a **new Mosh session automatically**, usual backoff, Zellij
    re-attaches; without → phase `remoteEnded(.serverGone)`, "Session ended on the server",
    Reopen (a new shell is the user's decision);
  - the remote program ended (Mosh has no exit status) → `remoteEnded(.programEnded)`, like an
    exit status over SSH. Over SSH a missing status means "killed" and reconnects; over Mosh it
    is the normal end.

### Resume after suspension and process death
- **Where:** Keychain, generic password, service `com.grlbrwrg.moshammer.mosh-sessions`,
  account `mosh-session.<key>`, never synchronized. `<key>` is a random id per session;
  `sessions.json` stores only that id (`SessionRestoreRecord.moshSnapshot`).
- **Accessibility: `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`**, not `AfterFirstUnlock…`.
  Every read happens when the user has just opened the app. Writes happen in the foreground
  (after connect, every few seconds) and once on the way to the background, where the device
  may be locking; such a write may fail, and that is harmless: the previous snapshot stays, and
  a stale snapshot is a valid one (the sequence floor, `docs/mosh.md` "Nonce safety"; state
  numbers are re-synchronized on resume anyway). So the stricter class costs nothing, and a
  session key is not readable from a locked phone.
- **When:** once before `.connected` is published (so a resumed session has a new snapshot
  before it sends anything but the resume handshake), every 5 s if the state numbers or the
  size changed (an idle session writes nothing), and on `didEnterBackground`.
- **Never twice at once:** a snapshot is handed out through a lease. `claim` refuses while
  another transport holds the key; a new bootstrap `takeOver`s the key, after which the old
  transport's writes and deletes are no-ops (it may still be shutting down). A failed resume
  gives the key back, so the next attempt can try again; MoshKit's clock-range rule covers
  that sequential reuse.
- **Deleted** when the session is closed (which also shuts the server down), the remote
  program ended, or the server is gone; kept when the process just dies. A session closed
  while it has no connection is resumed once in the background only to shut its server down.
  Snapshots without a session are pruned at launch (an index entry lists the keys, since the
  Keychain wrapper cannot enumerate).
- **A failed resume** ("no answer" is ambiguous: server gone, UDP blocked here, or no
  network): with a startup command → bootstrap a new session; the old snapshot is dropped once
  SSH showed that the host is reachable, and kept when SSH fails too. Without one → the shell
  is declared gone only if SSH reaches the host (or ICMP said so); otherwise the attempt fails
  as a network error and the snapshot stays for the next one.
- **Repaint:** a resumed session gets a fresh engine at the current grid size and MoshKit's
  resize nudge repaints into it.

### SSH fallback
- **Inside the attempt:** when the bootstrap fails with `suggestsSSHFallback` (UDP gets no
  answer or is refused, `mosh-server` missing, no UTF-8 locale, no port, …),
  `MoshSessionTransport` connects `SSHTransport` with the same startup command. The UI sees one
  "Connecting…" and then the chip, once, for 8 s: "Mosh unreachable (UDP blocked?) — using
  SSH" (or the specific reason). SSH failures (authentication, host key, network) never fall
  back.
- **Sticky per session:** later reconnects of that session use SSH directly instead of waiting
  for UDP again. **Retry Mosh** (the chip while it shows, ⋯ menu, session list) starts a new
  attempt with Mosh. A session restored after the app ended tries Mosh first again.
- **The stray server** of a bootstrap whose UDP path is blocked is ended over the fallback's
  SSH connection (`kill <pid>` only if that pid is a mosh-server; the pid is in the server's
  own "detached, pid = N" line). When that is not possible it exits by itself after 60 s
  without a client.

### What Mosh changes for the terminal (measured against stock mosh-server 1.4)
- **Cell widths:** the server counts per code point; our engine clusters graphemes. The
  output of a Mosh leg starts with "mode 2027 off", so ZWJ emoji, VS16 emoji, skin tones and
  keycaps land where the server addresses them. Flags (regional indicators) still differ by
  two cells. The SSH fallback keeps clustering.
- **Scroll modes:** no automatic switching. In `scrollback` mode a Mosh session shows a one-time
  hint that local scrollback is patchy (only what scrolled past in the frames that arrived).
- **OSC 52, titles, bell:** see `docs/mosh.md`, "What the server passes on".

## Consequences
- API changes outside the app: Transport `SSHConnection.remoteAddress`; MoshKit
  `MoshTransport.serverProcessID`, `MoshBootstrap.Reply.serverProcessID` (+ public init);
  SessionKit `SessionConnection.resumable`, `SessionRuntime.Snapshot.link`/`.fallback`,
  `SessionRuntime.restart()`, `SessionPhase.remoteEnded`,
  `ReconnectMachine.remoteSessionEnded`/`userRestart`,
  `transportChanged(_:resumedRemoteSession:now:)`, `SessionChip.tapRetriesMosh`,
  `SessionPhase.chip(notice:link:fallbackNotice:now:)`, `SessionRestoreRecord.moshSnapshot`.
- A Mosh session whose server is unreachable for good but not known to be gone (NAT, UDP newly
  blocked) leaves that `mosh-server` running when the user starts a new session; with Zellij
  that is one more attached client until the host reboots or someone kills it. Stock mosh has
  the same property.
- A session's server address is fixed for its lifetime (`docs/mosh.md`). Moving between an
  IPv4 network and an IPv6-only one (NAT64) mid-session will show "No contact" until the old
  network is back; "New session" is the way out.
- Not verifiable on Linux: what iOS does to the UDP socket across suspension, `NWPathMonitor`
  with Tailscale, Keychain behaviour around locking, and everything visual. `docs/MANUAL_TESTS.md`
  "M6" covers it.

## Changes

### 2026-11-11 — waking up without a delay
The maintainer saw, on the phone, a status chip for two to three seconds when the app came back after
some minutes in the background, with the screen unchanged. Measured against stock mosh-server
(`docs/mosh.md`, "Waking up"; provenance S-15, S-16, T-11):

- **Cause.** `rebind()` sent a heartbeat from the new socket. The server does not answer a
  heartbeat, not even from a new address; it answers at its own next heartbeat, up to 3 s
  later. (After more than about 40 s of silence it answers the *first* datagram it hears at
  once; that was the heartbeat our timer sent through the old socket a moment before the
  rebind closed it, so the answer was lost and the rebind's heartbeat waited the full 3 s.)
  Meanwhile the transport reported "no contact" the moment the process ran again (its
  silence counted the time suspended), and the runtime, which counted from the return,
  showed "No contact for 2 s…" after its 2 s grace, until the heartbeat came.
- **MoshKit** now notices a pause by itself (the clock jumps), restarts its silence, forgets
  its timing, replaces the socket and sends a **wake probe**: a new input state that repeats
  the terminal size. The server answers that within a round trip (plus about 60 ms when the
  screen did not change) and nothing happens on the remote side. `rebind()` sends the same.
- **Silence after a return** is reported by the transport 3 s after the wake-up without an
  answer, never earlier and never counting the time away. The runtime's clamp to the moment
  of return stays as a second line. "Silence is counted from the return" above still holds;
  "the chip only appears after 2 s more" is now "after 3 s without an answer".
- **"No network — the session waits"** is shown when the path monitor says so for 2 s
  (counted from the return), without waiting for silence. "No contact for N s…" is only
  shown with a network path.
- **Never "Reconnecting…" for a live Mosh session** on return: the phase stays `connected`
  (test `returningAfterAnyTimeAwayShowsNothingAndTakesInputAtOnce`), input goes to the
  transport at once, nothing is dimmed. "Reconnecting…" on a Mosh profile now means one of:
  the session runs over the SSH fallback; the server is gone and a new session is being
  started (startup command); or the session is being restored after the app was ended and
  the first 3 s are over.
- **Restored after the app was ended:** the first attempt of a Mosh session says
  **"Resuming…"** for at most 3 s, then the ordinary chip. The resume handshake lost a
  repaint to our own one-state rule and took 230 ms longer than needed; fixed (P-5).
- **Wrong fallbacks after sleep:** a connect (bootstrap or resume) that was suspended while
  it waited for the first UDP answer failed the moment the process ran again ("UDP
  blocked?" → SSH fallback, or a new bootstrap instead of the resume). It now gets its time
  again. ICMP refusals from before a suspension no longer count towards "server gone".
- New API: MoshKit nothing public (behaviour of `rebind()`, `timeSinceLastContact()`);
  SessionKit `SessionLinkState.offlineSince`, `.resumeGrace`,
  `SessionRuntime.Snapshot.resumingSince`, `SessionPhase.chip(…resumingSince:…)`,
  `ReconnectMachine.isRestored`.
- Still only verifiable on the phone: `docs/MANUAL_TESTS.md`, "Mosh — waking from sleep".
