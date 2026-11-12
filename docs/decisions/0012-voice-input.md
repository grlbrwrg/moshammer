# 0012 — Voice input (M8)

Date: 2026-11-10

## Context
PLAN M8: dictate into the terminal (Claude Code prompts in German and English), on-device, from
the key bar, with a DE/EN toggle remembered per profile and three modes (`review`, `auto_send`,
`auto_send_enter`). Built on Linux with xtool: the Speech code is type-checked against the iOS
SDK but has never run. API facts below were taken from the SDK's `Speech.swiftinterface`
(Xcode 27.1 SDK, the ground truth for signatures), Apple's documentation and the WWDC25 session
277 "Bring advanced speech-to-text to your app with SpeechAnalyzer".

## Decisions

### Recognition
- **`SpeechAnalyzer` + `SpeechTranscriber`** (iOS 26 Speech framework), options
  `reportingOptions: [.volatileResults]`, nothing else: no `.fastResults` (trades accuracy for
  speed), no alternatives, no timing attributes, no etiquette replacements.
- **On-device only, no fallback.** Apple: "transcription is entirely on device but the models
  need to be fetched". There is no `SFSpeechRecognizer` and no `DictationTranscriber` path. A
  device where `SpeechTranscriber.isAvailable` is false, or a language without a model, gets a
  message ("… is not available on this device"). `DictationTranscriber` (also on-device, for
  older hardware) is a possible later addition.
- **Network: only Apple's model download.** CLAUDE.md allows no network calls other than the
  user's SSH/Mosh connections. Voice input adds one exception, made by iOS, not by our code:
  `AssetInstallationRequest.downloadAndInstall()` fetches the language model from Apple into
  system storage (shared between apps). It runs only after the user answered "Download the
  German speech model?" with Download. iOS does not report the size in advance, so the prompt
  does not name one; progress is shown as a percentage and can be cancelled. The asset *status*
  queries (`AssetInventory.status`, `supportedLocale(equivalentTo:)`) are system calls whose
  network behaviour Apple does not document.
- **Locale:** `SpeechTranscriber.supportedLocale(equivalentTo:)` for `de-DE` / `en-US`, and the
  locale it returns is the one passed on (comparing `Locale` values by hand is a known trap). A
  near match of the same language is accepted, another language is not.
- **Permissions:** the microphone only (`AVAudioApplication.requestRecordPermission`). Apple's
  sample asks for nothing else, and no Speech documentation page requires
  `SFSpeechRecognizer.requestAuthorization` for `SpeechAnalyzer`. `Support/Info.plist` still
  carries `NSSpeechRecognitionUsageDescription` next to `NSMicrophoneUsageDescription`: should
  an iOS version want that permission, it can show its prompt instead of ending the app.
  (PLAN says "in `xtool.yml`"; the project keeps plist keys in `Support/Info.plist`, referenced
  by `infoPath`.)
- **Audio:** `AVAudioEngine` input tap → `AVAudioConverter` (`primeMethod = .none`) to
  `SpeechAnalyzer.bestAvailableAudioFormat` (asked after the model is installed; the analyzer
  does not convert) → `AnalyzerInput` into an `AsyncStream` with a bound of 100 buffers
  (`.bufferingOldest`; a stalled recogniser drops new audio instead of growing memory). The tap
  block is built outside any actor and touches one object; the level meter is a mutex-guarded
  float read by a 15 Hz timer. `AnalyzerInputConverter` would do the conversion but is iOS 27+;
  the deployment target is iOS 26.
- **Audio session:** `.record` / `.measurement`, no Bluetooth option, active only while
  listening, deactivated with `notifyOthersOnDeactivation`. Other apps' audio pauses while
  dictating (it would end up in the microphone anyway) and resumes afterwards. Without the
  Bluetooth-HFP option AirPods are not used as the microphone, so they keep their playback
  quality and the iPhone's microphone is used. Engine and session run on a serial queue, not on
  the main thread.
- **Ending:** Done stops the engine, finishes the input stream and calls
  `finalizeAndFinishThroughEndOfInput()`; the transcriber's result stream then ends. If it has
  not ended after 4 s, the analyzer is cancelled and the tentative text is used as it is. Cancel
  and interruptions call `cancelAndFinishNow()`. Analyzer and transcriber are created per
  dictation (an analyzer cannot be reused after it finished).

### UX
- **Mic key: tap to start, tap again to stop.** Keys fire on release and the bar scrolls
  sideways (ADR 0009), so a key cannot start something on touch-down; hold-to-talk would need
  its own touch handling inside the scrolling bar and is left out. While a dictation runs the
  mic key is tinted, and the panel has a Done button.
- **Panel above the key bar** (`VoiceOverlayView`), covering the terminal's last rows instead
  of resizing it. Listening: level meter, language button (tap switches), live text (final
  solid, tentative grey, newest words visible), Cancel, Done. The terminal and the keyboard
  stay usable.
- **Review is the same panel, not a sheet:** an editable text field (autocorrection on, smart
  quotes/dashes off) with Cancel / Send / Send + ⏎. No presentation, so no keyboard-avoidance
  or focus hand-over between view controllers; the keyboard goes back to the terminal
  afterwards if it had it.
- **End of utterance is Done only.** `SpeechDetector` documents no end-of-speech event, so
  `auto_send` modes also send on Done, never on silence.
- **Modes:** `review` → the field; `auto_send` → text plus one trailing space, no Enter;
  `auto_send_enter` → text, then Enter. An empty transcript sends nothing, never a bare Enter.
- **Sending** (`SessionKit.VoiceSend`) goes through the session's `InputController` like a
  confirmed paste: bracketed when the remote program enabled mode 2004 (line breaks stay text);
  otherwise line breaks become spaces, so a dictation never runs a line by itself. Enter is a
  separate write 40 ms later. Sticky modifiers are neither applied nor consumed. The paste
  confirmation is not asked: the text is the user's own, shown before it is sent.
- **Post-processing** (`VoiceText`): control characters removed, whitespace collapsed, ends
  trimmed; review text keeps its line breaks and inner spacing. No punctuation, case or word
  changes, no spoken commands, no translation: German and English words stay as recognised.
- **Language:** the DE/EN action switches the profile's `voice.language` and saves it through
  the app's normal config save (backup, "comments will be lost" question). If it cannot be
  saved, the choice holds until the app ends. The DE/EN key shows the current language. While
  listening, a switch finalises the current recogniser, keeps the text and continues in the
  other language.
- **Voice settings are read from the current config,** not from the profile snapshot a session
  was opened with: a mode or language changed in the profile editor applies to live sessions.
- **Interruptions:** audio session interruption, route change (also: the engine stopped after a
  configuration change), background, app lock or cover → the microphone closes at once; what
  was heard goes to the review field whatever the mode (nothing is sent unseen after an
  interruption). Session switch or close drops the dictation. A model download is not stopped
  by the background; when it is done a toast says so and the mic key starts dictating.
- **Cues:** haptics on start and stop (`setAllowHapticsAndSystemSoundsDuringRecording`), the
  panel and the tinted mic key. No sounds.

### Structure
- `SessionKit/Voice` (Linux-tested): `VoiceMachine` (phases, events, effects),
  `VoiceTranscript`, `VoiceText`, `VoiceSendPlan`, `VoiceSend`, `VoiceLanguageSetting`.
- `MoshammerApp/Voice`: `VoiceInputController` (main actor; one per terminal screen, hence one
  capture at a time), `VoiceRecognizer` (Speech), `VoiceAudioInput` (audio), `VoiceOverlayView`,
  `TerminalViewController+Voice`.
- `SessionKit.LaterBuildNotice` is gone: no action is left that shows a "later build" toast.

## Consequences
- Nothing here has run. Ranked risks are in the M8 section of `docs/MANUAL_TESTS.md`; the first
  suspects are the asset/locale reservation flow, the audio format conversion and the result
  stream ending after Done.
- Transcripts are terminal content: never logged. Error alerts show system error descriptions
  only.
- `.measurement` turns off the system's input processing; if recognition quality or level is
  poor on device, `.default` mode is the first thing to try.
- No dictation into a session that is not connected; text in the review field stays there until
  the session can take it.

## Changes

### 2026-11-11 — send at once by default, push-to-talk
The maintainer: "remove the text review for the mic button (send immediately) and add a push to talk
mode".

- **Default mode is `auto_send`.** New profiles send the text (plus one space, no Enter) when
  the dictation ends. `review` stays a choice ("Review before sending" in the host editor) and
  is still where text goes after an interruption, when the recogniser stopped early, and while
  the session is not connected: nothing is sent unseen after something went wrong.
- **One-time change of existing files.** Earlier builds wrote `mode = "review"` into every
  profile, so a file cannot tell a chosen `review` from the old default. `[app]` gets a marker,
  `voice_defaults_v2 = true` (written by every save, present in a fresh config). A file without
  it has its `review` profiles changed to `auto_send` when it is loaded or imported
  (`Configuration.upgradeVoiceDefaults`, called by `ConfigCodec.decode` after the schema
  migrations; `LoadedConfig.voiceModeUpgraded` lists the profiles). It is not a schema
  migration: the format is unchanged, `schema_version` stays 1, and the file itself changes
  only with the next ordinary save (until then every load makes the same change again). The
  cost: someone who had chosen `review` on purpose has to choose it once more.
- **`voice.activation = "toggle" | "push_to_talk"`** (additive, default `toggle`, written only
  when set; "Mic key" in the host editor). This replaces "hold-to-talk … is left out" above.
  - *Touch.* The mic key lives in the sideways-scrolling strip, whose keys fire on touch up
    (ADR 0009). In push-to-talk mode its touch is read raw (`KeyButton.onTouch`) by the pure
    `SessionKit.VoiceHoldGesture`: a finger that rests 0.15 s within 10 pt starts the hold;
    moving further before that, or the scroll view cancelling the touch, abandons it, so a
    scroll never opens the microphone. When the hold begins the strip's pan recogniser is
    disabled until the finger lifts (the same measure key repeat uses), so the scroll view can
    neither scroll nor cancel the touch. `delaysContentTouches` stays off and
    `canCancelContentTouches` on: before the hold the scroll view must be able to take the
    touch. No long-press recogniser: it would have to be coordinated with the scroll view's
    pan and with the key's own control events; one touch read in one place is simpler.
  - *Rules* (`VoiceMachine`: `holdBegan`, `holdEnded`, `holdLost`). Release while listening is
    Done; the text goes where the mode says. Released before the microphone opened: nothing
    recorded, sent or shown. First use: if the permission has never been answered, or the
    model must be downloaded, the hold runs that flow and does not record afterwards. Sliding
    more than 60 pt away arms the cancel ("Release to cancel", disarmed again inside 48 pt);
    lifting there discards. A touch taken away by the system while listening is an
    interruption: the text goes to the review field. A tap shows "Hold to talk" (or, while
    something is running or the review field is open, does what a tap does in toggle mode).
  - *Latency.* On touch down the recogniser is pre-warmed (`VoiceRecognizer.prewarm`): asset
    check, analyzer, `prepareToAnalyze`, only when the permission is granted and the model is
    installed. No microphone, no audio session, nothing visible. The capture that starts
    0.15 s later takes it over; a scroll or tap discards it. The audio session and engine
    still start only when the hold begins, so the first syllable after the key goes down can
    still be lost; the start haptic marks the moment the microphone is open.
  - *Panel.* While held: "Release to send, slide away to cancel", no Done button (the finger
    is the Done button); Cancel stays.
  - *Accessibility.* With VoiceOver running, and for every accessibility activation, the mic
    key is a toggle whatever the setting; its hint says so.
  - A `voice` action on a gesture is always a toggle.
