# 0024 — Walking mode reads what Claude Code says from its own files, not from the screen

## Context
ADR 0023 had the agent end each reply with a summary between two marker rows and read
that block off the pane's screen (`zellij subscribe`). The first walk tests (2026-11-14)
showed two things:

- The maintainer found the marker convention silly and asked for everything the agent says to
  be read, without code blocks.
- The screen cannot give that. Claude Code 2.1.325 draws full-screen: a reply longer than the
  pane appears in one frame, its beginning is never on screen and not in Zellij's scrollback
  (`zellij subscribe --scrollback` returns nothing). Code is drawn without its fences, so
  it cannot be told from prose either. (The spinner also disappears while a long reply
  is written, which made the old reader announce the end of a turn too early.)

Claude Code keeps what is needed on the host, in files of the user's own account:

- `~/.claude/sessions/<pid>.json`: one line per running Claude Code with `sessionId` and
  `status` (`busy`, `idle`, `waiting`).
- `~/.claude/projects/<directory>/<sessionId>.jsonl`: the conversation, one JSON object
  per line, appended as each part of a reply is complete. The agent's text is Markdown, with
  fences.
- `/proc/<pid>/environ` of each Claude Code has `ZELLIJ_SESSION_NAME` and `ZELLIJ_PANE_ID`,
  which Zellij sets for whatever it starts in a pane.

The maintainer chose this source on 2026-11-14 over reading the screen (cut-off replies) and
over keeping the markers.

## Decision
- **Source.** One `sh` loop per Zellij session runs on an SSH exec channel for the length of
  the walk (`ClaudeSessionCommands.follow`). Once a second it matches the chosen panes to their
  Claude Code by the environment, prints new whole lines of each conversation in which the
  agent speaks, and prints the status when it changes. It starts at the end of each
  conversation: what was said before the walk is not read. Nothing is installed; the loop uses
  `sh`, `tr`, `sed`, `grep`, `tail`, `head`, `wc`, `ls`. `zellij subscribe` is no longer used.
- **What is read.** The text of the agent's replies in the main conversation
  (`ClaudeFollowEvent`): not its thinking, not tool calls or their results, not subagents.
  `WalkingSpeech` turns the Markdown into speech: code blocks are left out; emphasis marks,
  backticks, heading marks and bullets are dropped; a link is its label; a table is read row by
  row.
- **As it arrives.** Each part of a reply is spoken when it is written, with the agent's name
  before the first of a turn and after another agent spoke (`WalkingCoordinator`).
- **End of a turn.** Status `idle` after work, and nothing new said for 1.5 s
  (`WalkingPaneWatcher`). The microphone opens then, after the agent's last words are spoken. A
  turn without words is announced as "… finished."
- **Questions.** Status `waiting` is announced as "… is waiting for you", once per question, and
  not answered by voice (as in 0023). Since 2026-11-29 that also holds after the button and
  for a message with the agent's name: nothing is typed into an agent that is waiting, and
  the app says "… is waiting for you. Nothing was sent." (docs/security-audit.md, F12: the
  Enter after a message would take the answer that is marked in the question.)
- **Skip.** The button during an agent's words drops the rest of that turn and opens the
  microphone for that agent; the end of the turn is then announced.
- **The hint.** A message sent by voice ends with one sentence that says the reply is read
  aloud and should be short and plain (`WalkingMessage.hint`). No markers, and nothing is
  parsed out of the reply.
- **The pane list** shows only panes with a Claude Code, none ticked: a walk is usually with one or two.
- **A log for troubleshooting** (`WalkingLog`, asked for by the maintainer on 2026-11-14): the
  walk's events with times: the button, when the microphone opened, every partial and
  final result of the recogniser, why the listening ended, where a message went, the audio
  route. It holds what was heard, since that is what is looked for, and only the length of
  what agents say. It lives in memory, for the walk and until the next one starts, and is
  never written to a file or to the system log; "Copy log" puts it on the clipboard.
- Zellij 0.44+ is still required for the list, and for typing into a pane that is not in front.

## Consequences
- Walking mode works with Claude Code only, on Linux hosts (`/proc`). Another agent needs a
  reader of its own; a pane without Claude Code is not offered.
- The files are not a documented interface. A Claude Code that moves or renames them, or
  changes the status words, breaks walking mode until `ClaudeSessionCommands` follows (an
  unknown status counts as working, so the microphone does not open into the agent's words).
  The script is tested on Linux against a directory laid out like Claude Code's
  (`ClaudeFollowScriptTests`) and against real Zellij (`WalkingInteropTests`); the layout
  itself was checked by hand against 2.1.325.
  - 2026-12-31, 2.1.358: after `/clear` the session file also lists the former conversations
    (`formerNames`), each with a `sessionId`. The script took the last id in the file and
    followed an old conversation: the status arrived, the words did not ("… finished." after
    every reply). It takes the first now. A new status `shell` (the turn is over, a command
    still runs in the background) counts as `idle`; as an unknown status it counted as
    working, and the end of the turn was never announced.
- The follower reads conversation files that also hold tool results and whatever the user
  pasted. Only lines of the agent are sent to the phone, and of those only the reply text is
  used; a line with a tool call (which can carry a file's content) still travels over the SSH
  connection and is dropped on the phone. Nothing is stored or logged.
- A reply is heard up to about two seconds after it is written (one second of polling, and the
  wait for the end of a turn).
- Long replies are read in full; "skip" is the way out.
