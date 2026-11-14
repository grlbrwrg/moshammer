# 0023 — Walking mode: agents are heard and answered by voice, through Zellij's own commands

> **Changed by ADR 0024** (2026-11-14): the marked summary, the reading of the pane's screen
> and `zellij subscribe` are gone. What Claude Code says is read from its own files on the
> host. The rest of this record (side channel, talking back, voices, audio) stands.

## Context
The app drives coding agents in Zellij. On a walk the phone is in a pocket: the maintainer wants
to hear when an agent is done and what it says, and to answer by voice, for one or several
agents. Nothing may have to be installed on the host, and nothing may leave the phone except
over the user's own SSH connection (CLAUDE.md).

The terminal screen is a poor source: an agent's TUI redraws, one screen holds one pane's
last rows together with Zellij's frames, and over Mosh frames are skipped. Zellij 0.44 added what
is needed, per pane and without any of that:

- `zellij action list-panes --json`: the panes with tab name and title.
- `zellij subscribe --pane-id … --format json`: one JSON line per rendered frame of a pane.
- `zellij action paste|send-keys --pane-id …`: input for a pane that is not in front.

A run against Claude Code 2.1 in Zellij 0.45.1 (2026-11-14) showed that an agent follows an
instruction to end its reply with a summary between two marker lines, and that the block
arrives intact in the stream (frames from that run are the test fixture
`WalkingRecording`).

## Decision
- **Side channel.** Walking mode runs the three commands above on SSH exec channels next to
  the terminal connection (`ZellijPaneCommands`, streaming exec in `Transport`). Zellij 0.44 or
  newer is required; there is no fallback that reads the app's own screen.
- **Only a marked summary is read.** Every message sent by voice ends with
  `WalkingMarker.instruction`, which asks for at most three spoken-style sentences between a row
  `<<say` and a row `say>>`. `WalkingScreen` finds the blocks; `WalkingPaneWatcher` reports each
  once. A turn that ends without one is announced as "finished, without a summary". What is on
  screen when the walk starts is not read.
- **Permission questions are announced, not answered.** "Backend is waiting for permission";
  the user looks at the phone. Recognising the question and the working spinner is specific to
  Claude Code's screen and lives in `WalkingScreen.activity` alone.
- **Talking back** (`WalkingCoordinator`). After a read-out the microphone opens for a few
  seconds; the reply goes to the agent that spoke. The headphone button opens it at any other
  time, for the agent last talked to; a message that begins with an agent's name goes there.
  "repeat", "status" and "skip" are commands when they are the whole utterance. A wake word
  (continuous recognition) is left for later, after walk tests.
- **Sent at once.** `app.walking_read_back = true` repeats the message first; "cancel" or the
  button drops it.
- **The user picks the panes** from the list, agent-looking ones pre-ticked
  (`ZellijPane.looksLikeAgent`).
- **A voice per tab.** `app.walking_voices` maps a Zellij tab (`<session>/<tab>`) or a whole
  session to one of the device's voices (`WalkingVoices`); the start screen has a picker per
  pane. The app's own words keep the default voice, and the agent's name is still said first:
  it is what a reply is addressed with.
- **English only** at first, for the voice, the recogniser and the instruction.
- **The headphone button belongs to walking mode**, so the audio session is not mixable: iOS
  gives the button only to the app that is "now playing", and an app that mixes with others
  never is. Other apps' audio stops for the walk. (The maintainer chose the button over other
  audio on 2026-11-14; lowering other audio instead would hand the button back to the music app.)
- **The app plays silence between read-outs.** With the `audio` background mode iOS keeps an
  app running only while it plays or records. A walk is mostly silence, and the side channel
  must stay up to hear an agent finish; there is no server of ours that could send a push. One
  audio engine runs for the whole walk and plays silence when nothing else does.
- **Recognition stays on the device** (the existing `VoiceRecognizer`); speech output is
  `AVSpeechSynthesizer`. No new dependency.
- **Part of 1.0**, behind `app.walking_mode` (default `false`). The app declares the `audio`
  background mode; the audio session is active only while a walk is on.

## Consequences
- This widens the scope of the archived plan (decided by the maintainer on 2026-11-14) and
  makes the release wait on walk tests. If App Review objects to background audio, the switch
  and the background mode can be taken out without touching the rest.
- Agent output is spoken aloud and summaries pass through the app's memory; none of it is
  logged or stored. The instruction is visible in the agent's transcript on every voice message.
- A host without Zellij 0.44+, or where SSH is not reachable (a Mosh session whose SSH port is
  closed off after the bootstrap), has no walking mode; the app says what is missing.
- Text is typed into a pane by a command line built from dictated words. Every word of that
  command is single-quoted and control characters are removed (`ZellijPaneCommands.paste`), so
  speech cannot become shell syntax or end the paste early.
- Two identical summaries in a row from one pane are read once.
- When Claude Code changes its spinner row or its permission question, "finished, without a
  summary" and the permission announcement stop working until `WalkingScreen.activity` is
  updated; marked summaries do not depend on either.
- Playing silence to stay awake is what App Review looks for behind the `audio` background
  mode. Here the walk is started and ended by the user, is audible throughout as a session
  (Now Playing, cues, speech), and stops playing when it ends; whether Review accepts that is
  not known before a submission. This is the part of 1.0 most likely to be sent back.
- The side channel command is tied to the channel's input (`ZellijPaneCommands.tiedToInput`):
  without that, a `zellij subscribe` of a quiet pane stays on the host after the walk, until
  its next write.
- Open, to be answered on a walk: recognition and the side channel for an hour with the screen
  locked; whether "skip" can be heard while the app itself speaks.
