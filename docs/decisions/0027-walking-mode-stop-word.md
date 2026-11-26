# 0027: Walking mode: "stop" ends a read-out; a voice alone does not

## Context

ADR 0025 let any voice in the microphone stop a read-out, judged by loudness. On a walk
outdoors that was too sensitive: small wind noises stopped the read-out, and since no
words followed it started again from its beginning. The maintainer asked for a keyword
instead ("stop") that finishes the agent's turn.

ADR 0025 had ruled a keyword out because the recogniser is slow on the device (iOS 27,
`SpeechAnalyzer`): its first words arrive seconds after they were said, the rest when the
audio ends. That is how it behaves when left alone. It can be asked:
`SpeechAnalyzer.finalize(through: nil)` makes it report, as final results, everything it
has taken in so far, while the audio goes on.

## Decision

- **The word is "stop".** Said while the app speaks, it does what the headphone button
  does: the rest of that agent's turn is skipped and the microphone opens for a reply to
  it (after the tone); the app's own words just end; a message that is being read back is
  dropped. One rule for button and word (`WalkingCoordinator.Input.stopWord`).
- **A sound stops nothing.** While the app speaks the recogniser runs. The microphone's
  level (`WalkingVoiceGate`) only decides when to ask it: 0.3 s after a sound ended, once
  more 0.8 s later (it may not have taken all of the sound at the first asking), and
  every 1.5 s while a sound goes on (`WalkingStopWord`). Wind, steps or a cough cost a
  question to the recogniser; the read-out goes on.
- **What counts as the word:** one result of the recogniser, tentative or final, of at
  most three words that ends in "stop": "Stop.", "Okay, stop.", "Stop, stop!". A sentence
  that ends in "stop" is talk and is ignored. Only this one word: "okay" or "next" are
  said in passing, to others or by an agent.
- **The reply comes after the tone,** from a fresh recogniser. What is said in the same
  breath as "stop" is not a message; saying more than the word does not stop the
  read-out at all.
- **Talk-over by voice (ADR 0025) is removed,** with its restart of the read-out after a
  noise. Nothing chooses between the two: there is one way to interrupt by voice.
- **The setting stays `app.walking_talk_over`** (`headphones`, `always`, `off`), now for
  the word: same key, same values, so no schema change. In Settings it is "“Stop” ends a
  read-out".

## Consequences

- From the word to silence takes the 0.3 s, plus what the recogniser needs to answer.
  That time is not known yet; the walk's log has it ("stop word · heard 0.4 s after it
  was asked"). If it is seconds, the keyword is not usable and this needs another look.
- A "stop" the level did not pick up (very quiet, or drowned in a steady noise that the
  gate has taken for the surroundings) is heard only when the recogniser reports on its
  own, late. The button always works.
- Interrupting with a whole sentence is gone: it is "stop", the tone, then the sentence.
- With `always` on the speaker the recogniser hears the agent; an agent whose sentence is
  "Stop." ends its own turn. This is why `headphones` is the default.
- What the recogniser hears during a read-out is not put in the walk's log, only the
  number of words: on the speaker they may be the agent's words.
- 📱 Device checks: docs/MANUAL_TESTS.md, walking mode, section C (23f to 23j).
