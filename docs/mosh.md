# MoshKit: architecture

MoshKit is Moshammer's own Mosh client (ADR 0002): SSH bootstrap, then the State
Synchronization Protocol (SSP) over UDP, compatible with stock `mosh-server` 1.4.0. It
implements `TerminalTransport` and delivers host output as terminal escape bytes. It keeps
its own copies of the recent host screens (ADR 0019), so that it can use every frame the
server sends, and to show typed characters before the server confirms them (ADR 0020,
"Prediction"). It does not import TerminalCore.

Where each wire rule comes from: [`mosh-provenance.md`](mosh-provenance.md) (rule ids like
W-3 or S-9 below refer to it).

## Layers

```
MoshTransport            public API: TerminalTransport + rebind / snapshot / detach / resume
 ├─ MoshBootstrap        builds the mosh-server command, parses MOSH CONNECT, typed errors
 └─ MoshSession (actor)  thin driver: UDP socket (UDPLink), one timer, publishes state
     └─ MoshCore         the whole protocol as a state machine without I/O
         ├─ SSP sender (user input) and receiver (host output), RTTEstimator
         ├─ PredictiveEcho   local echo: guesses, epochs, verdicts (ADR 0020)
         ├─ HostScreen, HostScreenDiff, CharacterWidth   our copies of recent host
         │                screens, the diff between two of them (ADR 0019)
         ├─ TransportInstruction / UserMessage / HostMessage   hand-written protobuf
         ├─ Zlib         pure Swift inflate; stored-block deflate
         ├─ Fragment / FragmentAssembler
         └─ DatagramCodec, ReplayWindow, AESOCB3 (RFC 7253 over swift-crypto's AES block)
```

`MoshCore` takes inputs (`receive`, `userInput`, `resize`, `tick`, `networkChanged`,
`beginShutdown`) with the current time in milliseconds from an injected clock, and returns
datagrams, host bytes and events from `drain()`; `nextWakeup` says when to tick next. It is
deterministic, so the unit tests script loss, duplication and reordering against a scripted
server (`Tests/MoshKitTests/TestSupport.swift`). `MoshSession` only moves bytes between the
core and the socket.

No new package dependencies: `Transport`, swift-crypto (`Crypto`, `_CryptoExtras`), swift-nio
(`NIOCore`, `NIOPosix`). zlib is implemented in Swift instead of linking the system library:
the dev box has no zlib headers, and it keeps the iOS cross build free of a C shim. The
compressor only writes stored blocks (client instructions are tiny; the stock server accepts
them, rule W-6).

## Bootstrap

1. SSH connect and authenticate (`SSHConnection`), state `.connecting` → `.authenticating`.
2. One `exec`:
   `echo MOSHAMMER-SSH-CONNECTION "$SSH_CONNECTION"; 'mosh-server' new -s -c 256 -l 'LANG=C.UTF-8' [-p lo:hi] [-- argv…]`
   - Every word is single-quoted (sh, bash, zsh, fish).
   - A startup command is an **argument vector** after `--`; `mosh-server` executes it
     directly, without a shell (rule B-3). `MoshStartupCommand.shell("…")` wraps a command line
     as `/bin/sh -c 'exec "${SHELL:-/bin/sh}" -lc "$0"' '<command>'`, so the user's login shell
     runs it (PATH from `~/.profile`, like `SSHStartupCommand`).
   - Locales are tried in order (`C.UTF-8`, then `en_US.UTF-8`) when `mosh-server` reports
     that no UTF-8 locale is available.
   - If the shell cannot find `mosh-server`, the command is retried once through the login
     shell (`exec $SHELL -lc '…'`), because sshd runs commands in a non-login shell.
3. Parse stdout for a line that is exactly `MOSH CONNECT <port 1–65535> <22 base64 chars>`;
   anything else (MOTD, locale dump) is ignored, the last match wins. Failures become
   `MoshError.serverNotInstalled`, `.serverLocaleNotUTF8`, `.serverPortUnavailable`,
   `.bootstrapFailed`, `.invalidServerReply`.
4. Close SSH.
5. UDP target: the address the SSH connection reached (`SSHConnection.remoteAddress`, read
   before SSH is closed). That is exact for a name with several addresses and behind NAT.
   Only when the socket does not know its peer is the host name resolved again: sshd's own
   address if it is among the results (no NAT in between), else the first address of the
   family the SSH connection used (both known from `SSH_CONNECTION`), else the first.
6. The server's process id, from its `[mosh-server detached, pid = N]` line, is kept as
   `MoshTransport.serverProcessID` (not a secret): the app uses it to end a server whose UDP
   port turned out to be unreachable.

## Timers (all in `MoshCore`, milliseconds)

| Timer | Value | Notes |
|---|---|---|
| Retransmission | SRTT + 4·RTTVAR, 50…1000; 1000 before the first sample | doubles per attempt, capped at 3000; resets on progress, on `rebind()` and when contact returns. After a wake-up or `rebind()`, and in a process resumed from a snapshot, until the server is heard: 100, doubling (rule T-11) |
| Send interval | SRTT/2, 20…250 | minimum spacing of sends that carry new input. Only those sends count: an acknowledgement or heartbeat never holds back a keystroke (rule T-7) |
| Collection | 1 | after the first unsent keystroke: joins bytes written back to back. A key typed while the send interval is open leaves within 1–2 ms, like the stock client's |
| Acknowledgement | at once after applying (or adopting) a host state; repeated at most every 20 for diffs we cannot use | stock uses 100; see below (rule T-8) |
| Heartbeat | 3000 without sending | an instruction with old = new, no diff |
| No contact | 5000 without an authentic datagram (configurable); 3000 after a wake-up | `MoshLinkStatus.noContact`. Time during which the process was suspended is not counted |
| Pause | an input 1000 or more after the tick the core asked for | the process was suspended: see "Waking up" |
| Shutdown | resend every 100, give up after 3000 | |
| Resume nudge | every 1500 until a repaint arrives | |
| Size change | the next size waits until we hold a host state the server made in the previous one; at most max(300, 2·SRTT + 100), capped at 1000 | rule S-14, see "Size changes" |

A long jump of the clock (device sleep) causes one send, not one per missed interval, and
that send is the wake probe ("Waking up").

## Receiver

The server builds every frame as a diff from a state it believes we hold to its newest
state: the newest one it saw acknowledged, or one it sent after that (rules T-8, S-18). An
acknowledgement needs half a round trip and the server sends a frame every half round trip
(at least every 20 ms), so on any link whose round trip is longer than the frame interval
the base of a frame is two states behind the one before it. A diff is terminal escape
bytes that turn the screen of its base into the new screen; fed to a terminal that shows
another screen they give a wrong one (a diff that scrolls would scroll twice).

So the receiver keeps **its own copies of the host states the terminal went through**
(`HostScreen`: cells, cursor, rendition, scroll region, modes, titles, clipboard, bell
count), like the stock client does, and uses a diff in one of these ways:

1. **Its base is the state the terminal shows.** The server's bytes go to the terminal as
   they are (and are applied to our copy of that state, which gives the copy of the new
   one). This is every frame on a fast link, and every keystroke echo on a quiet screen.
2. **Its base is a state the terminal went through, and its bytes begin with exactly the
   bytes the terminal got since then** (rule S-13). Only the rest is fed. With no rest, the
   diff's state number is taken over and nothing is shown. Exact by construction; it needs
   no copy of anything, so it also works while the model is off (below).
3. **Its base is another state we hold a copy of** (rule S-17). The diff is applied to the
   copy of its base, which gives the copy of the new state, and the terminal gets **our
   own diff** (`HostScreenDiff`) from the copy of what it shows to that. With a new size
   that is a repaint, like the server's.

Everything else (a base we never received, or one we released) is dropped and answered
with our current state number, as before.

What is held, and for how long:

- A copy for every state the terminal was in, newest last. The server's instructions say
  which of its states we acknowledged last (the throwaway number); it never builds on an
  older one, so those are released (rule S-18).
- At most 16 states and 400 000 cells in all (never fewer than 2 states). Measured, the
  base is 2 states behind at 20 and 60 ms delay and 4 states are held (the server sends
  one frame per half round trip, so this does not grow with the delay); in the unit
  tests' networks with loss, duplication and reordering up to 5 behind. A base that fell
  out of the window is a dropped frame, and the server falls back to what we acknowledge.
- Rows are copy-on-write: a copy shares every row that did not change. See "Cost".

The model and its limits:

- `HostScreen.apply` is a terminal emulator for exactly what stock mosh-server 1.4.0
  writes into diffs (rule D-1; about twenty kinds of sequences). `HostScreenDiff` writes
  the same repertoire. Both are checked against the app's engine cell by cell
  (`MoshScreenEngineTests`) and against the server (`ScreenModelInteropTests`).
- **Anything else turns the model off** (`Statistics.hostDiffsNotModelled`): all copies are
  dropped and the receiver works with cases 1 and 2 only, which is the receiver of before.
  The next repaint (a diff with a size, rule S-9) starts the model again, because it
  describes the whole screen. A resumed process starts that way too.
- **The differ checks itself.** It applies every byte it writes to a working copy with the
  same emulator and reads cursor and cells back from there; when it is done the receiver
  asks whether that copy shows the new screen (`HostScreen.shows`). If it ever does not,
  the terminal gets a repaint of the new screen instead (`hostDiffsRepainted`). That has
  not happened in any test (random screen pairs, the interop suites); it is there so
  that a fault in the differ costs a repaint, not a wrong screen.
- **Bell, clipboard and title are state.** The server repeats them in every diff built on
  a state before them. Applied to copies they change the copy; the differ writes a bell
  when the bell counts of two copies differ and the clipboard or a title when their
  contents differ. The terminal gets each once (`eventsReachTheTerminalOnce`, interop
  `bellClipboardAndTitleArriveOnceOverASlowLink`). No second terminal emulator exists that
  could ring, set a clipboard or answer a query.
- **Scrolling.** When the top of the new screen is the shown screen moved up, our diff
  scrolls the terminal (`ESC[1;Nr`, line feeds at row N, `ESC[r`, as the server does,
  rule D-3) instead of repainting, so the rows that leave go to the engine's scrollback as
  they do with the server's own diffs. Local scrollback under Mosh is as patchy as it was:
  rows that scrolled through between two frames were never sent.
- **Cells.** Characters take the cells the server counts (rule D-5, `CharacterWidth`).
  After a wide character, a combining sequence or an emoji our diff addresses the next
  cell explicitly, so text after a flag stands where the server counts it also when the
  engine counts differently ("Cell widths").

Consequences:

- Nothing is ever shown twice or out of order: the unit tests check the screen under
  random loss, duplication and reordering (`convergesOverAnUnreliableNetworkWithScreens`),
  and byte for byte with the model off (`convergesOverAnUnreliableNetwork`).
- We acknowledge at once (stock: after up to 100 ms), so that the server's base is as new
  as possible. Acknowledging differently cannot replace the copies: with one state, using
  frame k makes frame k+1 (built on k−1) unusable, whatever is acknowledged when. That is
  the 50 % of "MoshKit before" in the table of "Continuous output".
- Every frame the server sends is shown, at the server's pace ("Continuous output").

### Cost

`screenModelCost` (`HostScreenTests.swift`; release build on the dev box, x86-64, one
thread; a phone core is in the same class), median per frame. "Apply" is the server's diff
onto our copy of its base; "diff" is writing our bytes for the terminal. A frame of case 3
costs both, a frame of case 1 only "apply". Every frame is built two states back, as on a
slow link.

| Screen | Frame | Apply | Diff | Our bytes |
|---|---|---|---|---|
| 84 × 40 | 5 rows scrolled in | 14 µs | 22 µs | 520 |
| | every cell repainted (a new rendition every 12 cells) | 50 µs | 151 µs | 4255 |
| | one row | 3 µs | 7 µs | 132 |
| | one cell (a keystroke's echo) | 0.1 µs | 1.3 µs | 9 |
| 200 × 60 | 5 rows scrolled in | 26 µs | 44 µs | 1157 |
| | every cell repainted | 148 µs | 540 µs | 13656 |
| | one row | 6 µs | 11 µs | 246 |
| | one cell | 0.9 µs | 4 µs | 11 |

For scale: the terminal engine itself takes 79 µs to parse a repaint of 84 × 40 and 293 µs
for 200 × 60 (measured the same day). At 50 frames a second the worst row above is 3 % of
one core; scrolling output is 0.2 %.

Memory: 16 bytes per cell. A copy that shares no row with another is 52 KiB at 84 × 40 and
187 KiB at 200 × 60; 16 of them 0.8 and 2.9 MiB. In practice 2 to 4 copies are held and
they share every row that did not change between them. The byte log of rule S-13 (up to
256 KiB) is as before.

## Sender

- User input is a list of actions (key bytes, resize) after the last acknowledged state. Every
  datagram carries everything since that state, so one arriving datagram is enough.
- A new state number is allocated only when there is new input; retransmissions and
  heartbeats repeat the newest number (rule S-4). At most 32 states are unacknowledged; more
  input waits in the queue.
- A paste is cut into 1 KiB actions and sent at most 16 KiB beyond the acknowledged state at a
  time; the queue is capped at 16 MiB (`write` throws beyond that).

## Size changes

`resize` only tells the server; the terminal emulator is resized by the app (when the view
changes). The server answers every size change with a diff that carries the new size and
repaints the whole screen (rule S-9), which also repairs whatever the emulator's own reflow
or diffs for the old size did to the screen in between.

One case gets no repaint: two size changes that reach the server in one instruction and end
at the size it had (a pinch there and back, the keyboard up and down). Stock mosh-server
then does nothing at all (rule S-14: no `SIGWINCH`, no repaint), and the emulator, resized
twice, keeps a displaced screen until something redraws it. Measured through the app's
session path: rows 30 → 18 → 30 left the screen scrolled by 12 rows for good. So the core
sends one size at a time: the next one (only the newest wanted) goes out when we hold a host
state that the server made after it had the previous size, or after a bounded wait when no
such state comes (loss). Every size we send therefore gets its own repaint. Cost: in a burst
of size changes the final size reaches the server one frame later.

A repaint for a new size that is built on a state the terminal has left is used all the
same when we hold a copy of that state (case 3 of "Receiver"): the terminal gets our
repaint of the new screen. Between the app resizing its emulator and that repaint, frames
for the old size still arrive and are painted into the resized emulator, through the
server's bytes or ours; the repaint puts it right, as before.

Not covered here, because the transport never hears of it: the app changing the emulator's
size and back without sending either size (`TerminalSessionPump` skips sizes that were
overtaken before they were sent). That leaves the same displaced screen over SSH and Mosh
(`MoshResizeInteropTests`, the "0 ms apart" scenarios).

## Latency

Measured 2026-11-10/11 with `keystrokeEchoLatency` (see "Tests"): one key typed into `cat`
on the docker test server, time from `write` to the first output that contains its echo;
link delay from `tc netem`. Median / 95th percentile in milliseconds; "before" is MoshKit
with the earlier timers (8 ms collection, 10 ms acknowledgement delay, acknowledgements
counted for the send interval, diffs only on the held state).

| One-way delay | Typing | SSH | Stock client | MoshKit | MoshKit before |
|---|---|---|---|---|---|
| 0 | a key every 300 ms | 1.7 / 1.9 | 13.2 / 13.8 | 13.7 / 14.0 | 19.5 / 22.4 |
| 0 | every 80 ms | 1.7 / 2.0 | 13.1 / 13.6 | 13.6 / 14.1 | 22.0 / 32.3 |
| 0 | first key after 3.5 s idle | 1.8 / 2.6 | 13.3 / 14.0 | 13.8 / 14.2 | 19.5 / 19.5 |
| 20 ms | every 300 ms | 42.0 / 42.3 | 53.6 / 54.2 | 54.3 / 55.0 | 60.6 / 70.9 |
| 20 ms | every 80 ms | 42.5 / 42.9 | 53.2 / 53.8 | 54.0 / 54.5 | 67.8 / 74.1 |
| 60 ms | every 300 ms | 122.4 / 123.1 | 133.8 / 134.6 | 134.3 / 135.0 | 164.5 / 432.9 |
| 60 ms | every 80 ms | 122.4 / 122.9 | 157.2 / 184.7 | 157.7 / 184.8 | 221.4 / 322.3 |
| 60 ms | every 15 ms | 121.6 / 121.9 | 162.4 / 192.4 | 168.2 / 234.8 | not measured |

Through the app's path (`TerminalSessionPump` → `MoshSessionTransport` → engine,
`MoshLatencyInteropTests`, loopback): Mosh 11.1 / 11.7, SSH 1.5 / 2.0. The glue adds nothing
measurable.

What the numbers are made of (same for the stock client, measured at a decrypting relay):

- About **10 ms in the server**: it collects output for a moment before it sends a frame
  (rule T-9). This is the whole difference to SSH on a LAN and cannot be changed by a client.
- The server sends **at most one frame per half round trip** (at least 20 ms apart). An echo
  that is ready earlier waits for the next frame: that is the "every 80 ms" row at 60 ms
  delay, for both clients. SSH has no such pacing.
- The client holds a key for 1–2 ms (collection), and keys typed faster than the send
  interval (20 ms, or half a round trip) are batched to it, as in the stock client.
- These are the server's echoes. What is *displayed* on a slow link is faster, for the
  stock client and for MoshKit: both show typed characters before the server confirms
  them ("Prediction"; the table there has the display times).

### Continuous output

`continuousOutputCadence` (`Tests/MoshKitTests/CadenceBenchmark.swift`), 2026-11-11: the
remote program prints without pause for 3 s; counted in the middle 2.1 s. "Server" is what
the server sent to that client (frames with screen content, at a decrypting relay);
"shown" is what became visible (chunks of `output`; for the stock client writes to its
terminal). "Before" is MoshKit with the screen model off: one state plus rule S-13.

| One-way delay | Output | Client | Server sends | Shown | Share | Between updates: median / p95 / max |
|---|---|---|---|---|---|---|
| 0 | `seq` | MoshKit | 49.5 /s | 49.5 /s | 100 % | 20.1 / 22.5 / 23.6 ms |
| | | before | 49.5 | 49.5 | 100 % | 20.1 / 22.0 / 22.6 |
| | | stock client | 49.5 | 49.5 | 100 % | 20.3 / 22.3 / 23.0 |
| 0 | animation | MoshKit | 49.5 | 49.0 | 99 % | 20.3 / 21.5 / 21.8 |
| | | before | 49.5 | 49.5 | 100 % | 20.3 / 21.0 / 21.6 |
| | | stock client | 49.5 | 49.5 | 100 % | 20.4 / 21.3 / 21.6 |
| 20 ms | `seq` | MoshKit | 42.9 | 42.9 | **100 %** | 23.4 / 25.3 / 25.9 |
| | | before | 43.8 | 20.0 | 46 % | 46.1 / 91.1 / 139.0 |
| | | stock client | 45.2 | 45.2 | 100 % | 22.1 / 23.4 / 24.2 |
| 20 ms | animation | MoshKit | 41.4 | 41.4 | **100 %** | 24.0 / 27.5 / 28.5 |
| | | before | 43.3 | 21.4 | 49 % | 45.8 / 66.7 / 187.5 |
| | | stock client | 45.2 | 45.2 | 100 % | 22.1 / 23.1 / 23.3 |
| 60 ms | `seq` | MoshKit | 15.7 | 15.7 | **100 %** | 63.8 / 66.4 / 66.7 |
| | | before | 16.2 | 7.6 | 47 % | 126.7 / 309.0 / 309.0 |
| | | stock client | 16.2 | 16.2 | 100 % | 62.3 / 63.8 / 64.5 |
| 60 ms | animation | MoshKit | 15.7 | 15.7 | **100 %** | 63.9 / 67.4 / 67.9 |
| | | before | 16.2 | 8.6 | 53 % | 65.6 / 320.9 / 320.9 |
| | | stock client | 16.2 | 16.2 | 100 % | 62.4 / 63.8 / 63.8 |

"Animation" is a program that repaints 20 rows in place a hundred times a second. Our
client's own counters in the MoshKit rows at 20 and 60 ms: every frame in the window
rebased (100 and 110 at 20 ms, 40 and 25 at 60 ms), none continued byte for byte, none
dropped, nothing outside the model; at most 4 states held, the base at most 2 behind. The
server's frames were built on the state acknowledged last or on a newer one it had sent
(rule S-18; the split varies from run to run), never on an older one, for either client.

The server sends us a frame every 23.4 ms at 20 ms delay where the stock client gets one
every 22.1 ms: its pace is half the round trip it measures from our timestamp replies, and
our reply waits for the frame to be processed, which in this unoptimised test build takes
about a millisecond with the model (0.04 ms optimised, "Cost"). Before the model the gap
was 22.9 ms.

Keystroke echoes are unchanged (`keystrokeEchoLatency`, same day, with the model: a key
every 300 ms 13.8 / 14.3 ms at 0 delay, 54.2 / 54.8 at 20 ms, 134.5 / 135.2 at 60 ms; every
80 ms at 60 ms delay 154.7 / 183.0, stock client 155.5 / 183.4), and so is waking up
(`wakeLatency`: first server datagram after 118 ms, a resumed process repainted after
149 ms).

- The server sends the same frames to all three; its pace is half the round trip it
  measures (rule T-9), at least 20 ms.
- With one state every second frame was built on a state the terminal had left, and
  dropped. Now all of them are used: at 20 and 60 ms delay every frame is case 3 of
  "Receiver" ("rebased"), none is dropped.
- The stock client acknowledges about every fifth state at 0 and 20 ms and every second at
  60 ms (it waits up to 100 ms, rule T-4); we acknowledge every one.

## Prediction

Local echo (ADR 0020, rules E-1 … E-14): on a slow link a typed character is on screen at
once, as a guess, and the server's state that has seen the key confirms it or takes it
back. The idea, the epochs, the confirmation by echo acknowledgement and the underline
are the USENIX paper's (section 3); which keys are guessed, that every row has to prove
itself anew and the modes `adaptive`, `always`, `never` are in `mosh(1)`. Everything
below that level is our own design, made from those descriptions and from watching the
stock binaries. `PredictiveEcho`
(`Sources/MoshKit/SSP/PredictiveEcho.swift`) holds and judges the guesses; `MoshCore` draws.

**A guess** is what one key does to the screen: the cells it changes and where it leaves
the cursor, at absolute positions, made on the confirmed host screen plus every guess
before it.

| Key | Guess | Not guessed when |
|---|---|---|
| A printable character (any that takes one or two cells) | At the end of the text: the character at the cursor. Inside text: the character, and the text after it (up to the first two blank cells) moved right | it would touch the last column; the cursor would land on a non-blank cell (a pane's frame); the text runs to the margin; the cursor waits to wrap; it joins the character before it (combining marks, joiners) or is a regional indicator |
| Backspace (`DEL`) | The cell before the cursor empties (both cells of a wide character); inside text the text after the cursor moves left | at the start of a row; the same margin rules |
| Cursor left, right (`ESC [ D/C`, `ESC O D/C`) | The cursor moves by one character | the cell it would move over is blank (the end of the text, a prompt) |
| Everything else | nothing: Enter, Tab, Escape, control keys, other sequences, a write of more than 64 bytes (a paste) | |

The rendition of a guessed character is the foreground and background (and bold, faint,
italic) of the cell it is typed into. When the server's cell arrives it is shown as the
server painted it, also while the guess still waits for its verdict.

**Epochs.** A key that is not guessed starts a new epoch. So does the cursor being in
another row than at the last guess, a change of the host's cursor visibility (a program
that turns the cursor off is probably drawing the screen itself), a new size, and a
wrong guess. The guesses of an epoch are made, but shown only
once the server has confirmed a printed, non-blank character of that epoch. This is what
keeps passwords off the screen: at a password prompt nothing is ever confirmed. It also
covers `less` and an editor's command mode, where keys are commands. Cursor movement,
blanks and backspace confirm nothing: in command mode the cursor moves as guessed.

**Verdict.** Every guess knows the key bytes of the session up to its key; every input
state we send covers key bytes up to some count; the echo acknowledgement of a host state
(rule S-12) names an input state. A guess is judged when a host state arrives whose echo
acknowledgement covers it:

- *Right* when the confirmed screen holds every cell the guesses up to it predicted (the
  character, not its colors) and the cursor is where they leave it. The acknowledgement
  comes about 50 ms after the server passed a key on, so the screen may already show keys
  that follow: the screen is compared with the guesses up to the acknowledged one, and in
  turn with those plus each later key the server held when it made the frame.
- *No verdict* when that fails but the server already held a key after these guesses
  that is not guessed (Enter): the frame may show what that key did.
- *Wrong* otherwise. Wrong guesses leave the screen with the same output chunk that
  brings the server's frame.

After a wrong guess, and when the server's screen shows what a key that was not guessed
did, the guesses that still wait were made for a screen that turned out different. They
are **made again** on the confirmed screen, as a new epoch: those for keys the server did
not hold yet when it made that screen are guessed afresh; keys it held are taken to be in
the screen already. This is why predictions come back after Enter while someone keeps
typing on a slow link: without it every guess would be made on a screen that lacks the
keys in flight. It takes two frames: one that shows what Enter did, one that confirms a
character of the new line.

A wrong guess that was on screen makes the client cautious: for 5 s an epoch needs three
confirmed characters instead of one.

**Time.** Verdicts need no timer: the server's 50 ms decide (paper). One safety net: a
guess whose key the server holds (it acknowledged the input state) but whose
echo acknowledgement does not come within 500 ms plus two retransmission timeouts is
withdrawn. A guess whose key the server does not hold yet is kept, through any outage:
the keys are on their way, and nothing says the guess is wrong. After a wake-up the wait
starts again.

**When guesses are shown** (`mosh.prediction`, per host, default `adaptive`):

| | Shown | Underlined |
|---|---|---|
| `adaptive` | smoothed round trip above 35 ms, until it is below 25 ms; or a guess has waited 250 ms for its verdict | round trip above 100 ms, until below 80 ms; or a guess has waited 500 ms |
| `always` | on any link | as above |
| `never` | nothing is guessed | |

Why 35 ms: an echo over Mosh takes the round trip plus 10 to 15 ms (table in "Latency"),
so at 35 ms a character is about 50 ms behind its key, three frames of a 60 Hz display,
and a guess saves all of that; below 25 ms it would save 35 ms or less, and a wrong guess
would flicker for nothing. The gap between the two keeps a link near the threshold from
switching back and forth. It is also where the stock client was seen to start (below).
Without an estimate (before the first sample, after a wake-up) the last decision stands.
The underline (the paper's, for high-delay connections) says "this is not from the host
yet": at 100 ms a guess waits 150 ms or more for its verdict (round trip plus the
server's 50 ms), long enough to see and to wonder.

**Drawing.** The terminal shows `confirmed screen + visible guesses`, a `HostScreen`
value, with the cursor where the last visible guess leaves it. Whenever that changes (a
key, a host state, a deadline) the terminal gets `HostScreenDiff` from what it shows to
what it should show. Server bytes never reach a terminal that shows guesses: before a
frame's bytes the guesses are taken off (our diff back to the confirmed screen), then
come the bytes a client without prediction would feed (the server's own, or ours for a
frame built on an earlier state, "Receiver"), then the guesses go back on over the new
state. All of it is one chunk of `output`, so a terminal that draws between chunks never
shows the screen without the guesses. A frame without terminal bytes (an echo
acknowledgement) takes nothing off. With no guess visible nothing is added: on a fast
link the output is byte for byte what it was (`onAFastLinkNothingIsShownAndTheBytesAreTheServers`).

**Off** whenever the model is off ("Receiver"): after a diff outside the repertoire until
the next repaint, in a resumed process until its repaint, between a size change and its
repaint, while closing, and for keys typed while the consumer of `output` is far behind.
Guesses on screen are taken back at that moment.

**In a running session** `MoshTransport.setPrediction(_:)` changes the mode; turning it
off takes guesses back at once. `MoshSessionTransport` passes it to the leg in use and to
later ones; the app calls it when the host's `mosh.prediction` changes.

### Measured

`predictionDisplayLatency` (`Tests/MoshKitTests/PredictionInteropTests.swift`), 2026-11-11:
time from a key to the first output that shows it, typed into `cat` on the docker test
server (the schedule of `keystrokeEchoLatency`: a key every 300 ms, every 80 ms, every
15 ms, and after 3.5 s of idleness), link delay from `tc netem`. Median / 95th percentile
in milliseconds. The stock client is the `mosh-client` 1.4.0 binary in a pty with
`MOSH_PREDICTION_DISPLAY` set (`mosh(1)`), observed from outside.

| One-way delay | Client | `never` | `adaptive` | `always` |
|---|---|---|---|---|
| 0 | MoshKit, a key every 300 ms | 13.8 / 14.3 | 13.8 / 14.3 | 0.5 / 0.7 |
| | stock client | 13.2 / 13.7 | 13.2 / 13.7 | 0.4 / 0.5 |
| | MoshKit, every 80 ms | 13.8 / 14.3 | 13.7 / 14.0 | 0.5 / 0.6 |
| | stock client | 13.1 / 13.5 | 13.1 / 13.6 | 0.3 / 0.4 |
| | MoshKit, every 15 ms | 29.2 / 39.9 | 27.2 / 37.8 | 0.5 / 25.3 |
| | stock client | 21.3 / 31.9 | 22.2 / 30.7 | 0.3 / 24.1 |
| 20 ms | MoshKit, a key every 300 ms | 54.0 / 55.1 | **0.5 / 0.7** | 0.5 / 0.6 |
| | stock client | 53.4 / 53.8 | 0.2 / 0.3 | 0.3 / 0.3 |
| | MoshKit, every 80 ms | 53.7 / 54.2 | **0.5 / 0.7** | 0.5 / 0.7 |
| | stock client | 53.2 / 53.6 | 0.3 / 0.5 | 0.3 / 0.4 |
| | MoshKit, every 15 ms | 60.1 / 69.7 | **0.5** / 61.8 | 0.5 / 60.8 |
| | stock client | 62.0 / 73.7 | 0.3 / 61.3 | 0.3 / 60.3 |
| 60 ms | MoshKit, a key every 300 ms | 134.2 / 134.9 | **0.5 / 0.7** | 0.5 / 0.7 |
| | stock client | 133.4 / 135.6 | 0.2 / 1.7 | 0.2 / 1.6 |
| | MoshKit, every 80 ms | 157.9 / 184.3 | **0.5** / 36.6 | 0.5 / 37.5 |
| | stock client | 151.6 / 179.2 | 0.2 / 33.6 | 0.2 / 35.9 |
| | MoshKit, every 15 ms | 154.7 / 185.1 | **0.7** / 167.2 | 0.7 / 167.0 |
| | stock client | 159.8 / 190.0 | 2.0 / 166.1 | 0.8 / 170.2 |

- With prediction a typed character is on screen half a millisecond after the key (the
  time `write` takes to reach the state machine and its output to come back; the stock
  client's 0.2–0.4 ms is a `read` from its pty). The 95th percentile in the faster phases
  is the first characters of a line: they wait until the server has confirmed one (two
  keys at 80 ms apart and 60 ms delay, about ten at 15 ms apart), for both clients alike.
- `adaptive` at 0 delay is the server's echo, as with `never`, for both clients. At 20 ms
  (a round trip of a little over 40 ms) both predict. In between, the stock client was
  seen to predict nothing at 16 ms each way, in the first phase only at 17 and 18 ms, and
  throughout from 19 ms (rule E-14); ours starts when its estimate passes 35 ms.
- "First key after 3.5 s of idleness" (not in the table): 0.5 ms for two of the three
  keys with prediction, the server's echo for the first, which follows Enter.
- Both clients underline at 60 ms (a round trip above 100 ms; the stock client was seen
  to start between 42 and 51 ms each way, rule E-14).

Cost: a keystroke with a visible guess is one `HostScreenDiff` of a cell (about a
microsecond, "Cost"); a frame that arrives while guesses are visible costs two more of
them. Keystroke echo with prediction off, continuous output and waking up are unchanged
(same day, with prediction built in. `keystrokeEchoLatency`, which runs with `never`: a
key every 300 ms 14.0 / 14.6 ms at 0 delay, 54.5 / 55.2 at 20 ms, 134.2 / 135.0 at 60 ms;
every 80 ms at 60 ms delay 158.2 / 185.4, stock client 154.1 / 181.9.
`continuousOutputCadence`, with the default `adaptive`: every frame shown at 20 and 60 ms
delay, 23.1 and 63.6 ms between updates for `seq`, 24.3 and 64.2 for the animation.
`wakeLatency`: first server datagram after 117 ms, a resumed process repainted after
149 ms).

### What is not exact

- **The first characters after Enter** (or any key that is not guessed) come with the
  link's delay: one for someone who types slowly, a few for steady typing.
- **Programs that echo late.** The server acknowledges 50 ms after it passed a key on.
  A program that echoes later than that sees its character guessed, taken back and then
  echoed. Once: after that the caution rule holds guesses back.
- **Guesses that are wrong for a round trip:** backspace at the start of the input (the
  cursor steps into the prompt and back), an input box that wraps words before our margin
  rules apply (the character shows at the end of the old row first), a program that
  overwrites where we guess that text moves.
- **Selection and scrollback** see guessed characters while they are on screen.

## Roaming

Nothing depends on the local address. `MoshTransport.rebind()` opens a new UDP socket (new
source port, current source address), closes the old one and sends at once; the server
switches to the new address when it sees a newer authentic datagram (rule S-11). What it
sends is the wake probe of the next section, so the server also answers at once. The app
calls `rebind()` when the network path changes (`NWPathMonitor`) and on return to the
foreground. The session also replaces its socket by itself when a send fails or the socket
dies (at most once per second), and when it notices that the process was suspended.

## Waking up

A phone suspends the app, for seconds or for hours, and the user expects the session to be
there when the app is back: the screen current, the first key echoed, nothing in between.
Three things stood in the way (found 2026-11-11; measurements below).

**1. The server only answers what it has to (rules S-15, S-16).** Stock mosh-server answers
a datagram at once only if it is a *new input state that carries a user event*. A heartbeat
(old = new), even from a new address, and an empty new state are answered by the server's
next heartbeat, up to 3 s later. And a server that has not heard its client for about 40 s
stops sending altogether; it then answers the first datagram it hears at once, whatever it
is, but only that one. The stock client, stopped with `SIGSTOP` and continued, shows both:
answered after 16–18 ms when it was away for 60 s, after 2.3 s (the heartbeat) when it was
away for 20 s (rule T-12).

Our client made the worst of it: on waking, its timer sent a heartbeat through the old
socket, the app's `rebind()` replaced the socket a moment later and sent another heartbeat.
After a long sleep the first one got the server's one prompt answer, to a port that no
longer existed; the second one waited for the next heartbeat. After a short sleep both
waited.

So after a pause and in `rebind()` the core sends a **wake probe**: a new input state whose
only event is the size the server already has. The server answers within a round trip, with
the newest screen if it changed, else about 60 ms later with an echo acknowledgement; the
remote program gets no `SIGWINCH` and nothing is repainted (measured with a `trap … WINCH`).
The probe is an ordinary input state: it is retransmitted until acknowledged, a later one
replaces it, and it costs 8 bytes.

**2. Timers counted the time asleep.** The session's clock is `ContinuousClock`, which keeps
counting while the process is suspended (so that a pause shows as a jump; with a clock that
stops, the next heartbeat would be due seconds after the wake-up and nobody would know that
the socket is stale). The core takes an input that comes 1 s or more after the tick it asked
for as a pause (`MoshCore.isPause`, rule T-11) and then:

| What | Before | Now |
|---|---|---|
| Silence ("no contact", `timeSinceLastContact()`, `silenceTimeout`) | counted from the last datagram before the pause: reported the moment the process ran | starts at the wake-up; "no contact" after 3 s without an answer |
| First send | a heartbeat, by the timer; then one more from `rebind()` | the wake probe, at once, through the old socket and through a new one |
| Retransmission | old estimate (up to 1 s) | forgotten; 100, 200, 400 … ms until the server is heard, then from the first new sample |
| Round-trip estimate | kept; a datagram that waited in the socket could add a sample from the wrapped 16-bit clock | reset; replies to what was sent before the pause are no samples |
| Send interval for keys | counted from the last send, of any kind | a state that carries only sizes (a size change, the probe) does not hold back the next key |
| ICMP "port unreachable" twice over 1 s → server gone (P-6) | a refusal before the pause and one after it were "over 1 s" | evidence from before the pause is dropped |
| Connect timeout (first UDP answer) | expired during the pause: "UDP unreachable" on waking, which the app answers with the SSH fallback | starts again |
| Shutdown timeout | expired during the pause: given up without telling the server | starts again |
| Resume nudge | next one up to 1.5 s after the wake-up | at once |

A network change (`rebind()` without a pause) does the same, except that silence is not
restarted.

**3. The app showed it.** See "In the app" and ADR 0011, "Changes".

### Measured

`wakeLatency` (`Tests/MoshKitTests/WakeLatencyBenchmark.swift`), stock mosh-server 1.4.0 in
the test container, 2026-11-11. The phone's network is a relay process that behaves like a
NAT (a source port per client socket, 25 ms each way, nothing passes while the client is
away; "dead socket": the client's old ports stay dead afterwards). The app's part is one
call of `rebind()` at the wake-up. Milliseconds after the wake-up; "before" is the client
without the wake-up handling.

| Away | Socket | Client | First server datagram at a client that only looks | Echo of a key typed at the wake-up | Link status |
|---|---|---|---|---|---|
| 60 s, process stopped (`SIGSTOP`) | live | before | 3054 | 83 | "no contact" at once |
| | | now | 116 | 82 | in contact throughout |
| 60 s, process stopped | dead | before | 55 | 85 | "no contact" at once |
| | | now | 71 | 85 | in contact throughout |
| 2 s link cut, clock +1 h (the server still sends, S-15) | live | before | 2323 | 69 | "no contact" at once |
| | | now | 119 | 68 | in contact throughout |
| 2 s link cut, clock +1 h | dead | before | 2321 | 73 | "no contact" at once |
| | | now | 120 | 72 | in contact throughout |

Process death (the transport is dropped, a new one resumes from the snapshot): `connect()`
returns after 62–84 ms (the first answer) and the screen is repainted after 147–166 ms, the
same after 2 s and after 60 s away: two round trips, because a repaint needs a size change
there and back (rule S-14). Before the fix to the resume handshake (rule P-5) the repaint
took 385–402 ms.

On the phone the first datagram of a new process is easily lost (the radio, or a tunnel
such as Tailscale, is still coming up after a long time away). A resumed process therefore
repeats its handshake like one that woke up: after 100, 200, 400 ms… until the server is
heard (`ResumeTests.theFirstDatagramIsRepeatedQuicklyUntilTheServerIsHeard`). Before, the
repeat came after the 1 s of an unknown round trip and the next nudge after 1.5 s.

That was not the cause of the "Resuming…" of about two seconds the maintainer saw on every cold
start. The start timings (Settings → About → Copy start timings) showed five resume
datagrams without an answer, then a new session: the old `mosh-server` had aborted on the
first one. See rule P-6 under "Getting both directions back in sync".

Reading the table:

- "Only looks" is the case the maintainer saw: nothing typed, the screen is current when the first
  datagram arrives. Before, that was the server's next heartbeat (the wake-ups of the 2 s
  rows are placed 0.7 s after one, so 2.3 s; on average 1.5 s), and after a long sleep with
  a working socket the full 3 s, with "No contact for 2 s…" on screen for the last of them.
  With a dead socket after a long sleep it happened to be fast (the heartbeat through the
  old socket never reached the server, so the rebind's got the one prompt answer): that is
  the "sometimes". Now it is one round trip plus the server's echo acknowledgement delay
  (about 60 ms), or one round trip when the screen changed meanwhile.
- A key typed at the wake-up was always answered within a round trip: keys are user events.
  The delay was never in the typing, only in what the client knew and showed.
- With a dead socket nothing is lost but time: the probe through the old socket vanishes,
  the one through the new socket follows within a millisecond.
- The stock client is no faster where the comparison is fair (T-12): away for 20 s it
  hears the server 2.3 s after it is continued. It keeps its socket, so after a long sleep
  the server's one prompt answer reaches it.

Not measurable here: what iOS does to the socket of a suspended app (the three cases above
are what the relay models), and how long after the process runs again the app is told
(`willEnterForeground`). The core does not wait for either: the first thing that runs
after the pause, usually its own timer, sends the probe.

The server's address is fixed for the lifetime of a session (and of its snapshots).

## Failure detection

- **UDP unreachable while connecting:** no authentic answer within `udpConnectTimeout`
  (8 s) → `MoshError.udpUnreachable(.noResponse)`; ICMP port unreachable twice over at least
  one second → `.udpUnreachable(.portUnreachable)` (about 1 s). `suggestsSSHFallback` is true:
  the app can fall back to SSH and say why (PLAN risk table). A wrong key looks like no
  response, because the server ignores what it cannot authenticate.
- **Server gone later:** ICMP port unreachable, repeated → `.disconnected(.connectionLost)`,
  `failure == .serverGone`. Behind NAT or a port forwarder there is no ICMP: then only
  `linkStatus == .noContact`, and the session goes on unless `silenceTimeout` is set
  (default: never, like stock mosh, so a session survives hours without network).
- **Remote program ended:** the server's shutdown message → `.disconnected(.remoteClosed)`.
- **Server-side timeout:** by default `mosh-server` waits for its client forever. If the
  administrator set `MOSH_SERVER_NETWORK_TMOUT`, or the server was killed, the client sees
  silence (or ICMP) as above. A server that never hears from any client exits after 60 s
  (man page), which also cleans up after a bootstrap whose UDP path is blocked.

## Shutdown

- `close()` ends the remote session: the shutdown instruction is repeated until the server
  acknowledges it (the server process then exits) or 3 s passed.
- `detach()`, or just dropping the transport / killing the process, leaves the server
  running for a later resume.

## Resume

`MoshTransport.snapshot()` returns a `MoshSessionSnapshot` (Codable): server address and
port, the session key, a sequence-number floor, the last acknowledged input state, the last
applied host state and the terminal size. `MoshTransport.resume(from:cols:rows:)` continues
the session from another process.

**The snapshot contains the session key. The app must store it in the Keychain**, never in a
file or `UserDefaults`, and delete it when the session ends. The app uses
`kSecAttrAccessibleWhenUnlockedThisDeviceOnly` (ADR 0011: a write that fails because the device
is locking leaves the previous snapshot, and a stale snapshot is still valid). `description`, `debugDescription` and `dump()` redact the key.
Take a snapshot after connecting and when the app goes to the background; it costs nothing on
the wire.

### Nonce safety

AES-OCB breaks if a (key, nonce) pair is ever used twice. The nonce is the direction bit plus
our 63-bit sequence number, and the key lives as long as the server session, so a resumed
process must never repeat a sequence number that any earlier process of the session used, even
when the snapshot is stale or is used twice.

1. **Floor.** A snapshot's `sequenceFloor` is the newest used sequence number plus 2^40. The
   session that handed out a snapshot refuses, as a hard stop (`MoshError.sequenceExhausted`),
   to ever send a sequence number at or above the lowest floor it handed out. 2^40 datagrams
   are about 35 years at 1000 per second. So whatever the old process did after the snapshot,
   it stayed below the floor.
2. **Clock range.** A resumed process starts at
   `max(sequenceFloor, unixMilliseconds << 20) + random(0 ..< 2^20)`. Two resumes from the
   same snapshot therefore start in different ranges, unless they start in the same
   millisecond, and one process would have to send more than 2^20 datagrams per elapsed
   millisecond to reach the next one's range.
3. **Chains.** A snapshot of a resumed session has its floor 2^40 above that session's
   numbers, so the rules apply again.
4. **No wrap.** Resume refuses to start above 2^62, and sending stops below 2^63.

What remains: two processes resumed from the *same* snapshot while the wall clock moved
backwards between them by less than the first one's lifetime in datagrams/2^20 milliseconds
(for example both in the same millisecond with random offsets closer than the datagrams
sent). The app should avoid double resumes anyway (they would fight over the server); the
clock range makes an accidental one harmless in practice. Covered by
`ResumeTests.noNonceIsEverReusedAcrossStaleAndRepeatedResumes` and friends.

The server's direction uses the other half of the nonce space and its own counter, which the
server process keeps.

State numbers and fragment ids of a resumed process also start at that sequence number: a
state number is only allocated together with a datagram, so they stay unique as well.

### Getting both directions back in sync

- **Input** (rule P-6). The server may hold input states the snapshot does not know: the
  process before us sent them after the snapshot was stored (on the phone typically a size
  change when the app is left). It may also have thrown the snapshot's state away. A state
  that becomes the server's newest must begin with its newest so far; stock mosh-server
  1.4.0 **aborts** otherwise (`user.cc:69: Assertion '*i == *my_it' failed`, observed
  2026-11-12 on every cold start of the app; the session was lost and replaced by a new
  one after 1.6 s). So with `A` the snapshot's acknowledged state:
  - The first instruction makes state `A + 1` from `A` and carries only the resize nudge.
    If the server's newest is `A`, this is its next state. If it holds `A + 1` already, or
    does not hold `A` any more, it ignores the instruction. No other number is safe in all
    three cases.
  - Until the server is heard, only that instruction is repeated; nothing else is built.
    Keystrokes typed meanwhile are held back.
  - Every server instruction names the newest input state the server holds (rule S-7).
    `A`: our first state is on its way, go on. `A + 1`: go on from it, but it may be the
    old process's state of that number, without our nudge; if no repaint comes with it, the
    next nudge follows after 300 ms instead of 1.5 s. Anything else: we rebase on it and
    send the nudge again. Later states are numbered from the sequence number, as before.
  - Then the held keystrokes go out. A server with nothing to say answers an ignored
    instruction only at its next heartbeat (3 s at worst); one that has output we have not
    acknowledged answers at once.
  - The app stores the snapshot a second time 1 s after it was left, so the usual case is
    the first one (`SessionRuntime.backgrounded`).
  - Not covered: closing a resumed session before the server was heard sends the shutdown
    on the snapshot's base (the server is ending anyway).
- **Screen.** The new process has no screen and no copies of host states, so no diff has
  a usable base (the model starts with the repaint). A diff that changes
  the terminal size is a full repaint, independent of its base (rule S-9). So we send a
  **resize nudge**: a size that differs from the wanted one (`rows + 1`, alternating
  `cols`/`cols + 1` every 1.5 s so that one of them is certain to differ from the server's
  current size). The first size-changing diff the server made *after it saw this process's
  input* (its ack names our first state or a later one) is adopted as our state. If it has the nudge
  size it is not shown; we then request the real size and that repaint, built on the adopted
  state, goes to the terminal. Remote programs see two `SIGWINCH`. The server builds that
  repaint on the state we adopted; a frame with only the nudge's echo acknowledgement may
  arrive in between and move our state number on, and the repaint is taken all the same
  (rule P-5): it paints everything, and only the never-shown nudge screen lies between.
- The terminal emulator must start empty (or be reset) when resuming; the first bytes it
  gets begin with a clear-screen repaint.

## Known limitations

- **Prediction** (local echo) covers typing, backspace and cursor left/right at the
  cursor, not after Enter until a character was confirmed, and not where the model is off
  ("Prediction", "What is not exact"). Everything else comes with the network delay plus
  about 10 ms that the server waits before it sends a frame ("Latency").
- **The screen model knows mosh-server 1.4.0's diffs.** Another server version that writes
  something else turns it off until the next repaint (`hostDiffsNotModelled`): frames
  built on a state the terminal left are then dropped again, nothing worse.
- **Bells between two held states ring once**, also when the remote program rang twice:
  the server's diffs do not say how often (rule D-4).
- **The right margin.** Where a wide character did not fit at the end of a row, the empty
  cell it left may have another background after one of our diffs than after the
  server's bytes (the engine keeps more about that cell than a screen copy holds).
- **No scrollback from the server**: Mosh synchronizes the visible screen only. Use Zellij.
- **IPv4/IPv6:** address literals and resolution handle both and the datagram size fits
  IPv6, but only IPv4 was tested (the test container is IPv4 only).
- **Address of the server** is fixed for a session and its snapshots. A phone that moves
  between an IPv4 network and an IPv6-only one (NAT64) cannot reach the old literal from the
  new network.
- **Output backpressure:** `output` is an unbounded stream. The server paces frames (at most
  50 per second, each at most a screen repaint), so it stays small in practice.
- **Compression:** client datagrams are not compressed (stored blocks).
- **iOS:** UDP uses BSD sockets through `NIOPosix` on all platforms (not Network.framework).
  Not yet run on a device. The app calls `rebind()` on path changes and on return to the
  foreground; whether the old socket survives a suspension is not known (see "Waking up").
- If `close()` is called during the SSH bootstrap after `mosh-server` already started, that
  server is left alone and exits by itself after 60 s without a client.

## Tests

- Unit (always): `swift test --filter MoshKitTests` — OCB vectors, datagram, fragments,
  protobuf and zlib (including truncated and random input), RTT, the state machine under
  scripted and random loss/duplication/reordering, resume and nonce safety, bootstrap
  parsing, and `LoopbackTests` (the real `MoshTransport` against a scripted server on a
  loopback UDP socket: ICMP unreachable, no-contact status, rebind, detach/resume).
- Interop (`MOSHAMMER_INTEROP=1`, test container up): `MoshInteropTests` against stock
  mosh-server 1.4.0. Assertions use `TestScreen`, a small test-only screen model, not
  TerminalCore.
  - `tc netem` needs root in the container: the test uses `podman exec` / `docker exec`
    (override with `MOSHAMMER_CONTAINER_EXEC`) and is skipped when neither works. Under
    rootless podman the port forwarder runs inside the container's network namespace and
    reaches `mosh-server` over `lo`, so netem is applied to `lo` *and* the default-route
    device (netem on `eth0` alone has no effect there).
  - `LossyRelay` gives the same coverage (20 % loss and 50 ms delay per direction, or a
    black hole) without privileges.
  - `stockClientAcceptsOurBootstrap` runs the stock `mosh-client` as a black box when it and
    `python3` are installed.
  - `rapidResizesKeepTheSessionInStep`: a size there and back, then bursts of random size
    changes while the remote program keeps printing; every burst ends with a repaint that
    is exactly the remote program's screen.
  - `keystrokeEchoLatency` (`LatencyBenchmark.swift`): the latency table of "Latency"
    below, for SSH, MoshKit and the stock client, with generous bounds. One-way delays from
    `MOSHAMMER_BENCH_DELAYS` (default `0,20`; the numbers below used `0,20,60`);
    `MOSHAMMER_BENCH_TRACE=<phase>` adds the datagram list of a phase (times, numbers and
    sizes only).
  - `wakeLatency` (`WakeLatencyBenchmark.swift`): the table of "Waking up". The link is cut
    for 2 s and the session's clock jumps by an hour, with a live and a dead old socket,
    with and without the wake-up handling; then a resume from a snapshot. Needs `python3`
    (the relay). `wakeLatencyAfterARealSuspension` does the same with the test process
    stopped for a minute (`SIGSTOP`), which freezes every test in the process: it only
    runs with `MOSHAMMER_WAKE_BENCH=1` and should be run alone
    (`--filter wakeLatencyAfterARealSuspension`; `MOSHAMMER_WAKE_SECONDS`, `MOSHAMMER_WAKE_DELAY`).
  - `continuousOutputCadence` (`CadenceBenchmark.swift`): the table of "Continuous
    output": frames sent, acknowledged and shown for MoshKit, MoshKit with the model off
    and the stock client, for `seq` and a full-screen animation; asserts that we show
    what the server sends. Same `MOSHAMMER_BENCH_DELAYS`.
  - `ScreenModelInteropTests.swift`: `theServersDiffsAreModelledAndOurCopyIsTheScreen`
    (renditions, modes, scroll regions, insert and delete, the last column, the
    alternate screen, a pager, `top`, a second of `seq`, an animation, through a relay
    with 30 ms each way: after every step our copy of the screen equals what `TestScreen`
    makes of the output, and nothing was outside the model),
    `aZellijSessionIsModelled` (Zellij's interface and a second of output in a pane),
    `ourCopyOfTheScreenStartsRightAtAnySize` (rule S-19),
    `bellClipboardAndTitleArriveOnceOverASlowLink`, `charactersTakeTheCellsTheServerCounts`
    (rule D-5).
  - `PredictionInteropTests.swift` (through a relay with 60 ms each way):
    `typingAtAPromptIsShownAtOnceOnASlowLink` (every character after the first of a line
    is on screen within a few milliseconds, also after backspace and typing inside the
    line; the end is the server's screen), `onAFastLinkNothingIsGuessedOntoTheScreen`,
    `whatIsTypedIntoASilentReadIsNeverShown` (`read -s`: not one typed byte reaches the
    terminal; the server's echo acknowledgement judges the guesses),
    `aModalFullScreenProgramEndsWithTheRightScreen` (a stand-in for an editor with a
    command and an insert mode, in Perl: `vim` is not in the test image),
    `aSearchInLessEndsWithTheRightScreen`, `typingInAZellijPaneIsPredictedAndEndsRight`,
    `thePredictionSettingAppliesToARunningSession`, and `predictionDisplayLatency`, the
    table of "Prediction", "Measured" (same `MOSHAMMER_BENCH_DELAYS`; the stock client in
    the same three modes next to ours).
- Unit, prediction: `PredictionTests` (a scripted server whose states are screens, and a
  user whose keys, echoes and echo acknowledgements are stepped by hand: epochs, verdicts,
  editing, the margin, wrong guesses, timeouts, an outage, size changes, the model going
  off, resume, the setting; and `theTerminalEndsWithTheServersScreenWhateverWasGuessed`:
  a remote line editor behind a network that loses, duplicates and reorders, where after
  every chunk of output a terminal fed with it shows what the client believes it shows,
  and the end is the server's screen).
- Unit, the screen model: `HostScreenTests` (the emulator; the differ on random screen
  pairs: `old.apply(diff(old, new)) == new`), `HeldScreenTests` (the receiver with a
  scripted server whose states are screens: base lag, loss, reordering, bounds, release,
  events once, an unknown sequence, a new size, resume, random networks),
  `screenModelCost` (the table of "Cost"; `MOSHAMMER_SCREEN_BENCH=1`, release build).
- SessionKit, always: `MoshScreenEngineTests` (our copies and diffs against the app's
  engine: one engine gets all output, another a mix of server bytes and our diffs, and
  they must show the same cells, renditions, wrap marks, cursor, modes and title).
- SessionKit, always: `MoshPredictionEngineTests` (prediction against the app's engine:
  steady typing into a remote line editor over 5 to 150 ms each way; now and then the
  engine is compared with one that was painted the screen the client believes it shows,
  guesses and all; at the end with one that got the remote program's output only).
- SessionKit, same switch: `MoshLatencyInteropTests` (keystroke → engine through
  `TerminalSessionPump`, Mosh against SSH in turns) and `MoshResizeInteropTests` (size
  changes while output flows, engine screen against the remote program's own screen, over
  SSH and over Mosh).

## In the app (M6, ADR 0011)

A profile with `transport = "mosh"` gets one `MoshSessionTransport` (`SessionKit`) per
connection attempt. It wraps `MoshTransport` and decides, in this order:

1. **Resume** from the snapshot stored under the session's key, if there is one and no other
   transport holds it (`MoshSnapshotStore` leases: never two users of one snapshot).
2. **Bootstrap** a new session.
3. **SSH fallback** when the bootstrap failed with `suggestsSSHFallback`: the same startup
   command over `SSHTransport`, with the reason for the state chip.

The host's `mosh.prediction` (`docs/config.md`) goes into `MoshOptions.prediction` when a
connection is made, and to the running one through `MoshSessionTransport.setPrediction`
when the config changes (`SessionSettingsUpdate.moshPrediction`): local echo follows the
setting without a reconnect.

`SessionRuntime` then treats the connection by what it is: a Mosh connection is told to
`rebind()` on return to the foreground and on network changes and is never reconnected for
those: the phase stays `connected`, nothing is dimmed, input is taken at once. Its
`linkStatus` becomes "No contact for 12 s…" in the chip while the session stays connected
(on return to the foreground: 3 s after the wake-up without an answer, never for the time
away); "No network — the session waits" when the path monitor says so for 2 s. A session
that is restored after the app was ended says "Resuming…" for up to 3 s, then
"Reconnecting…"; `failure == .serverGone` (or a silence timeout, when one is set) starts a new
session for profiles with a startup command and ends a plain shell.

### `[profiles.mosh]` → `mosh-server`

| Setting | Effect |
|---|---|
| `server_command` | the program instead of `mosh-server` (a path; no arguments) |
| `udp_port_range = [first, last]` | `-p first:last`. Needed when only some UDP ports reach the host: the docker test server forwards 61001–61011 |
| `locale` | tried first for `-l LANG=…`, then `C.UTF-8`, then `en_US.UTF-8` |
| profile `startup_command` (or the Zellij picker's, per session) | `-- /bin/sh -c 'export COLORTERM=truecolor; exec "${SHELL:-/bin/sh}" -lc "$0"' '<command>'`: run by the login shell, like over SSH. Empty: `$SHELL -l` the same way |

### Snapshots

Stored once before the session counts as connected, then every 5 s if the acknowledged input
state, the host state or the size changed, and when the app goes to the background. Deleted
when the session is closed, its program ended or its server is gone. `sessions.json` holds
only the snapshot's key (a random id).

### SSH fallback and the server that was started in vain

When the UDP port does not answer (8 s in MoshKit, 6 s in the app) or is refused, the session
continues over SSH. The `mosh-server` that the bootstrap started is then ended over that SSH
connection: `kill <pid>`, only if `ps` says the pid is a mosh-server. Where that does not work
(no `ps`, the bootstrap was cancelled, SSH failed too), the server exits by itself after 60 s
without a client (rule B-5).

Fallback reasons: UDP unreachable ("Mosh unreachable (UDP blocked?) — using SSH"),
`mosh-server` not found, no UTF-8 locale, no UDP port, `mosh-server` did not start, UDP
socket or address problems. SSH failures (authentication, host key, network) never fall back.

### What the server passes on

Stock `mosh-server` 1.4.0 keeps its own model of the screen and sends what it models; other
sequences of the remote program never reach the client. Measured against the test container
(`MoshSessionInteropTests`, and a one-off probe of the raw host bytes), 2026-11-10:

| Remote program sends | Arrives? |
|---|---|
| BEL | yes |
| OSC 52 set, selection `c` | yes, re-encoded as `ESC ] 52 ; c ; <base64> BEL` (also when sent with ST) |
| OSC 52 set, selections `p`, `s`, `cp`, or an empty selection (`ESC ] 52 ; ; …`) | **no** |
| OSC 52 read request (`c;?`) | yes, as is. The engine never answers it (no event, no reply) |
| OSC 2 window title | yes, as state: the title at the time of a frame. A title that is replaced before the next frame (by the prompt, say) is never seen |
| OSC 0 from the shell prompt | yes. OSC 1 (icon title): not reported by the engine. One explicit OSC 0 right after an OSC 1 did not arrive in our test |
| Bracketed paste (`?2004`), mouse reporting (`?1000`, `?1006`), focus events (`?1004`) | yes |
| 24-bit colour SGR | yes |
| Alternate screen (`?1049`) | handled by the server; the client only sees the repaint. So the engine's "scrollback" collects whatever scrolled past in the frames that arrived: patchy, and full-screen programs leave traces in it |
| OSC 8 hyperlinks | **no** (the text arrives; URL detection on the grid still works) |
| Synchronized output (`?2026`), cursor style (DECSCUSR) | **no** |
| Window size (our resize) | reaches the remote program (`stty size`) |

Consequences for the app: clipboard copies only get through Mosh with selection `c`. A
program's `ESC ] 52 ; c ; …` inside Zellij 0.45 does (Zellij passes it on with `c`; interop
test); tools that send another or an empty selection do not. Zellij inside Mosh keeps its own scrollback, which is why Mosh
profiles should scroll with wheel events; in `scrollback` mode the app says once that local
scrollback is patchy and changes nothing.

### Cell widths

The server addresses cells by its own count, per code point. The app's engine clusters
graphemes (DEC mode 2027) and would use two cells for an emoji ZWJ sequence that the server
counts as six. `MoshSessionTransport` therefore starts the output of a Mosh leg with
`ESC [ ? 2027 l`. With that, these land in the cell the server reports
(`wideAndEmojiCellsAreWhereTheServerCountsThem`): CJK, Hangul (also conjoining jamo),
Devanagari, Arabic, combining marks, emoji, ZWJ sequences, VS16 emoji (`❤️`, `⚠️`), skin
tones, keycaps, box drawing, Powerline/Nerd Font private-use glyphs. Without it, ZWJ
sequences, VS16 emoji, skin tones and keycaps were 1–4 cells off.

**Known difference:** a flag (two regional indicators) is 2 cells for the server and 4 for
the engine without clustering, so text after a flag on the same row is drawn two cells to the
right until the row is repainted. The SSH fallback is not affected (no preamble, clustering
stays on).

## Open points for other modules

- `Transport`: `TransportError` has no Mosh cases. `MoshTransport` maps `MoshError` to the
  closest existing case (`MoshError.transportError`) and exposes the precise value as
  `MoshTransport.failure`. A case like `TransportError.mosh(detail:)` would be cleaner.
- `MoshTransport` does not re-resolve the server's name after a network change (see "Known
  limitations": IPv4 ↔ NAT64).
