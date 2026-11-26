# 0026: Walking mode: the microphone stays open for the whole walk

## Context

On the first walks with the phone locked, listening failed right after a read-out:
`AVAudioEngine.start()` for the microphone threw an unspecified hardware error
(`com.apple.coreaudio.avfaudio` 2003329396). With the phone unlocked, and after the
on-screen button, it worked. iOS does not let an app begin recording while it is in the
background or the device is locked; it may go on with a recording that already runs.

Until now every listening opened a microphone engine of its own and closed it afterwards.

## Decision

- The walk's one audio engine (`WalkingKeepAlive`, which already plays the silence that
  keeps the app alive) also has the microphone, from the start of the walk, which is
  always in the foreground, to its end.
- A listening (and the stop word, ADR 0027) plugs into that microphone
  (`VoiceMicrophoneFeed`). While none is on, the buffers are dropped where they arrive:
  not analysed, not stored, not sent anywhere.
- The feed follows route changes: the engine is restarted with the new input format and
  the conversion for the recogniser is rebuilt.
- Dictation in the terminal is unchanged: its microphone is open only while dictating.

## Consequences

- iOS shows its microphone indicator for the whole walk, not only while the app listens.
  docs/PRIVACY.md says so.
- Bluetooth headphones are in their headset profile for the whole walk. They already
  were: the audio session is play-and-record from the start.
- After a phone call the engine is started again with the microphone, possibly in the
  background. Resuming a recording after an interruption is allowed, but this is not
  checked on a device yet.
- 📱 Device checks: docs/MANUAL_TESTS.md, walking mode, section E.
