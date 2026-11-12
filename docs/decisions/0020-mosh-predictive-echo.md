# 0020 — Mosh: predictive local echo

Date: 2026-11-11

## Context
Over Mosh a typed character appears after the round trip plus about 10 ms in the server
(`docs/mosh.md`, "Latency"): 54 ms at 20 ms one-way delay, 134–157 ms at 60 ms, more on a
cellular link. The stock client hides that by showing typed characters at once and taking
them back if the server disagrees (USENIX paper, section 3: speculative echo). MoshKit did
not. ADR 0019 left the pieces: the client's own copy of the confirmed host screen, the
echo acknowledgement per host state, and a differ between two screens.

The licensing rule of ADR 0002 stands. What is known about how the stock client predicts
comes from the paper (epochs, the echo acknowledgement and its 50 ms, underlining on
high-delay links), from `mosh(1)` (which keys, "every row and every control character
has to prove itself anew", the modes `adaptive`, `always`, `never`, inserting before
existing text) and from watching the stock binaries. Where those are silent the design
below is ours, and `docs/mosh-provenance.md` (rules E-1 … E-14) says which is which.

## Decision

**Where it lives.** `PredictiveEcho` (`Sources/MoshKit/SSP/PredictiveEcho.swift`) is a value
inside `MoshCore`, sans-IO like the rest. It holds the guesses and judges them; it never
touches the terminal. `MoshCore` asks it for the screen to show (the confirmed `HostScreen`
with the visible guesses over it) and sends the terminal `HostScreenDiff` from what it
shows to that. Drawing a guess, changing it and taking it back are the same operation.
Nothing outside MoshKit changed except the setting.

**What is guessed** (`mosh(1)` names the keys: normal typing, backspace, left and right
arrow; the cells are our design):
- A printable character at the cursor, as many cells as the server counts
  (`CharacterWidth`). At the end of the text it is written; inside text the rest of the
  text moves right (up to the first two blank cells), as a shell or an editor in insert
  mode does.
- Backspace (`DEL`): the cell before the cursor empties, or the text after it moves left.
- Cursor left and right (`ESC [ D/C`, `ESC O D/C`), only over text.
- Not guessed: anything else (Enter, Tab, Escape, control keys, other sequences, a write
  of more than 64 bytes), characters that join the one before them, regional indicators,
  anything in or into the last column or at the start of a row, a character whose cursor
  would land on something (a pane border), anything while the cursor waits to wrap.

**Epochs** (paper, `mosh(1)`). A key that is not guessed starts a new epoch; so does the
cursor being in another row than at the last guess, a change of the host's cursor
visibility, a new size, the model going off, a wrong guess. The guesses of an epoch are
made but not shown until the server has confirmed a *printed, non-blank character* of
that epoch. So nothing typed at a password prompt, in `less`, or in an
editor's command mode is ever on screen, and after Enter typing shows again once the
first character of the new line came back. Cursor movement and blanks confirm nothing
(in an editor's command mode the cursor moves as guessed, and the next key is a command).

**Verdicts** (paper: by echo acknowledgement). A guess is tied to the input state that
carried its key by counting key bytes. When a host state arrives whose echo
acknowledgement covers it, the guess is right if the confirmed screen holds every cell it
predicted and the cursor where it predicted it, wrong otherwise. Two things the paper
does not spell out and observation forced:
- The acknowledgement comes about 50 ms after the server passed the key on (rule S-12), so
  the screen may already show later keys. The screen is therefore compared with the
  guesses up to the acknowledged one *and*, in turn, with those plus each later key the
  server already held when it made the frame.
- A frame may already show what a key that is not guessed did (Enter). Guesses before
  such a key that do not match are then dropped without a verdict.

**After a wrong guess, or a key that was not guessed:** the guesses still waiting were made
for a screen that turned out different. They are made again on the confirmed screen (keys
the server did not hold yet when it made that screen), as a new epoch. Without this,
someone who types steadily on a slow link would never get predictions back after Enter:
every guess would be made on a screen that lacks the keys in flight. A guess that was
visible and wrong makes the client cautious: for 5 s an epoch needs three confirmed
characters instead of one.

**Time.** The paper's client has no timeouts of its own: the server's 50 ms decide. Ours
has one as a safety net for a case that should not occur: a guess whose key the server
holds but that got no echo acknowledgement within 500 ms plus two retransmission timeouts
is withdrawn. A guess whose key the server does not hold yet (loss, an outage) is kept:
nothing says it is wrong, and the keys are on their way. It gets underlined after 500 ms.

**When guesses are shown** (`mosh.prediction` on the host, default `adaptive`; the three
modes and what `adaptive` means are `mosh(1)`'s: "on slower links and to smooth out
network glitches"; the numbers are ours):
- `adaptive`: when the smoothed round trip is above **35 ms**, until it falls below
  **25 ms**; also once a guess has waited 250 ms for its verdict (a slow moment on a fast
  link: the manual page's "to smooth out network glitches"). Reasoning: an echo over Mosh
  takes the round trip plus 10–15 ms (`docs/mosh.md`, "Latency"), so at 35 ms a character
  is about 50 ms behind its key, three frames of a 60 Hz display, and that is what a guess
  saves; below 25 ms it would save 35 ms or less, and a wrong guess would flicker for
  nothing. It is also where the stock client starts: observed, it shows nothing with
  16 ms of delay each way, some guesses with 17 and 18 ms and all from 19 ms on, a round
  trip of 32 to 38 ms plus what the hosts add (rule E-14). The first plan
  was 60/40 ms; that the stock client predicts at a round trip of 40 ms, where an echo
  takes 54 ms, moved it.
- Unconfirmed guesses are **underlined above 100 ms**, until below 80 ms (the paper's
  underline on high-delay connections), and when a guess waited 500 ms. At 100 ms a guess
  waits 150 ms or more for its verdict (round trip plus the server's 50 ms): long enough
  to see, and to wonder whether the host has it. The stock client: no underline with
  42 ms each way, some with 45 and 48 ms, throughout from 51 ms on (rule E-14).
- `always`: on any link. `never`: nothing is guessed. Epochs apply in every mode.
- Changed in a running session through `MoshTransport.setPrediction`; the app does that
  when the config changes.

**The terminal never gets the server's bytes while it shows guesses.** With guesses on
screen it does not show the base of any diff. So before a frame's bytes (the server's own,
or ours for a frame built on an earlier state) the guesses are taken off, and after it
they go back on over the new state, all in the one chunk of output the frame produces.
The bytes between are exactly those a client without prediction feeds. When no guess is
visible nothing changes at all: on a fast link the output is byte for byte what it was.

**Off whenever the model is off** (ADR 0019): a diff outside the repertoire, a resumed
process before its repaint, the time between a size change and its repaint, a closing
session, and while the consumer of the output is far behind.

## Why this shape
- **Exactness comes from the differ**, which checks itself (ADR 0019). A guess is cells in
  a `HostScreen`; it cannot leave anything behind that the differ would not remove.
  `PredictionTests` feed every byte to a second emulator and compare it at every step
  with what the client believes the terminal shows; `MoshPredictionEngineTests` do the
  same with the app's engine, and compare the end with an engine fed the remote
  program's output only.
- **Absolute cells, not a replay.** A guess that is replayed on every new screen would be
  applied twice when the echo arrives before its acknowledgement. Cells at fixed
  positions are simply equal to what the server painted then, and a cell that already
  shows the guessed character is left as the server painted it (its colors win).
- **The prediction is conservative where the app is used**: Zellij panes have a frame, so
  nothing is typed over a non-blank cell the cursor would land on, and moved text stops
  at two blank cells instead of pushing the frame.

## Consequences and limits
- The first character after Enter (and after anything else that is not guessed) is not
  predicted, and with steady typing on a slow link the first few are not: one frame to
  see what the key did, one to see a character echoed.
- A program that echoes later than the server's 50 ms sees its characters guessed,
  withdrawn and then echoed: a flicker, once, then the caution rule holds guesses back.
- Wrong guesses that are shown for a round trip: backspace at the start of the input (the
  cursor steps into the prompt and back), a line editor that wraps words before the
  margin (the character appears on the old row first), a program that overwrites where
  we assume it inserts.
- Scrollback and selection see guessed characters for a moment, as they see any content.
- Not measured on a phone, and not against remote programs other than bash, `less`,
  Zellij and a modal test editor (`vim` is not in the test image).
