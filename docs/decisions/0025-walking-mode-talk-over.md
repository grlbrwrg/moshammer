# 0025: Walking mode: talking stops the read-out

**Superseded by [0027](0027-walking-mode-stop-word.md):** outdoors, wind stopped the
read-outs. A voice no longer stops one; the word "stop" does.

## Context

A read-out can be long, and the only way to stop one was the headphone button. The
maintainer asked for a spoken way, such as a keyword ("understood").

A keyword cannot work with the recogniser as it behaves on the device (iOS 27,
`SpeechAnalyzer`): its first words arrive about 4 s after the microphone opened, the rest
only when the microphone is closed. The agent would talk on for seconds after the word.

## Decision

- **Talk-over.** While the app speaks, the microphone and the recogniser already run. A
  voice in the microphone (`WalkingVoiceGate`: a level clearly above the quietest so far,
  for 0.3 s; not in the first 0.6 s of an utterance) stops the read-out at once. No
  keyword is needed.
- **What was said is the message.** The listening that follows takes over the open
  microphone, so the words that stopped the read-out are part of the reply, which goes to
  the agent that was speaking. "understood", "got it", "okay", "skip", "stop" or "next"
  alone send nothing.
- **A noise costs nothing.** If no words follow, the read-out starts again. The rest of an
  agent's turn is dropped only once words are in.
- **Not while a message is read back:** there only "cancel" counts.
- **Setting `app.walking_talk_over`:** `headphones` (default), `always`, `off`. On the
  speaker the microphone hears the read-out itself, and how much of it iOS removes
  (voice-chat processing) is not known; `always` is there to try it.
- When a read-out ends without talk-over, its microphone is closed and the listening
  opens a fresh one: what the old one heard may be the agent's words (speaker).

## Consequences

- During a walk the microphone is now open while the app speaks, not only after it. The
  audio still stays on the device and nothing is kept (docs/PRIVACY.md).
- With `always` on the speaker, the recogniser may hear the agent's words before the
  user's; they would be part of the message. This is why it is not the default.
- Tuned without device data: wind or steps may pass for a voice (the read-out then starts
  again), or a quiet voice may not. The walk's log says "talk-over · a voice while
  speaking" when it fires.
- 📱 Device checks: docs/MANUAL_TESTS.md, walking mode, section C (23f to 23i).
