#if canImport(UIKit) && canImport(Speech)
import AVFoundation
import MediaPlayer
import MoshammerConfig
import SessionKit
import UIKit

/// The English voices of the device, for walking mode's read-outs (ADR 0023).
enum WalkingVoiceCatalog {
    /// Installed English voices, the best quality first, then by name.
    static func english() -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("en") }
            .sorted {
                if $0.quality.rawValue != $1.quality.rawValue { return $0.quality.rawValue > $1.quality.rawValue }
                if $0.name != $1.name { return $0.name < $1.name }
                return $0.language < $1.language
            }
    }

    /// The voice for the app's own words and for agents without one of their own: an
    /// enhanced or premium English voice when one is installed (US English first), else
    /// the system's `en-US` voice.
    static func defaultVoice() -> AVSpeechSynthesisVoice? {
        let better = english().filter { $0.quality != .default }
        return better.first { $0.language == "en-US" } ?? better.first ?? AVSpeechSynthesisVoice(language: "en-US")
    }

    /// The voice with this identifier; `nil` when there is none (any more) or no
    /// identifier was given.
    static func voice(identifier: String?) -> AVSpeechSynthesisVoice? {
        guard let identifier, !identifier.isEmpty else { return nil }
        return AVSpeechSynthesisVoice(identifier: identifier)
    }

    /// "Samantha (United States, Enhanced)".
    static func label(_ voice: AVSpeechSynthesisVoice) -> String {
        let region = Locale(identifier: voice.language).region?.identifier
        let place = region.flatMap { Locale.current.localizedString(forRegionCode: $0) } ?? voice.language
        let quality: String
        switch voice.quality {
        case .premium: quality = "Premium"
        case .enhanced: quality = "Enhanced"
        default: quality = "Standard"
        }
        return "\(voice.name) (\(place), \(quality))"
    }
}

/// Keeps the app running in the background for the length of a walk, and plays the cues.
///
/// ## Why the silence (ADR 0023)
/// iOS suspends an app with the `audio` background mode as soon as it neither plays nor
/// records. A walk is mostly silence: minutes pass between two read-outs, and in that time
/// the SSH side channel (`WalkingFeed`) must stay connected to notice the next one. So one
/// `AVAudioEngine` runs from the start of the walk to its end, with a player node that
/// loops a buffer of silence. Nothing else in the app keeps it alive in the background.
/// When the walk ends the engine stops and the app is suspended as usual.
///
/// The cues are played through the same engine: system sounds do not reliably reach
/// headphones while the app is in the background.
@MainActor
final class WalkingKeepAlive {
    let engine = AVAudioEngine()
    /// The walk's microphone (ADR 0026): open as long as the engine runs, because iOS does
    /// not let a locked or backgrounded app start recording. What it picks up goes to the
    /// listening that is on, and nowhere otherwise.
    let microphone = VoiceMicrophoneFeed()
    private let silence = AVAudioPlayerNode()
    private let cues = AVAudioPlayerNode()
    private var format: AVAudioFormat?

    private static let sampleRate = 44_100.0

    /// Starts the engine and the silence; also after an interruption or a route change
    /// stopped the engine.
    func start() throws {
        let format = try self.attachedFormat()
        if !engine.isRunning {
            // Again after every stop: the input's format changes with the route.
            let input = engine.inputNode
            input.removeTap(onBus: 0)
            let inputFormat = input.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else { throw VoiceAudioError.noInput }
            input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat, block: Self.tapBlock(microphone))
            engine.prepare()
            try engine.start()
        }
        silence.stop()
        if let buffer = Self.buffer(format: format, seconds: 1, fill: { _ in 0 }) {
            silence.scheduleBuffer(buffer, at: nil, options: .loops)
        }
        silence.play()
    }

    /// Built in a nonisolated static context: the block is called on an audio thread and
    /// must not inherit the main actor.
    private nonisolated static func tapBlock(_ microphone: VoiceMicrophoneFeed) -> AVAudioNodeTapBlock {
        { buffer, _ in microphone.deliver(buffer) }
    }

    func stop() {
        guard format != nil else { return }
        if engine.isRunning {
            silence.stop()
            cues.stop()
        }
        engine.stop()
    }

    /// Three short tones that cannot be mistaken for one another:
    /// listening: one high note; sent: two rising notes; dropped: two falling notes.
    func play(_ cue: WalkingCoordinator.Cue) {
        // A player node must not be started while the engine is stopped (an interruption).
        guard let format, engine.isRunning else { return }
        let notes: [Double]
        let length: Double
        switch cue {
        case .listening: (notes, length) = ([880], 0.12)
        case .sent: (notes, length) = ([660, 990], 0.08)
        case .dropped: (notes, length) = ([440, 330], 0.08)
        }
        guard let buffer = Self.tone(format: format, notes: notes, noteLength: length) else { return }
        cues.scheduleBuffer(buffer, at: nil, options: [])
        if !cues.isPlaying { cues.play() }
    }

    private func attachedFormat() throws -> AVAudioFormat {
        if let format { return format }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 1) else {
            throw VoiceAudioError.converter
        }
        engine.attach(silence)
        engine.attach(cues)
        engine.connect(silence, to: engine.mainMixerNode, format: format)
        engine.connect(cues, to: engine.mainMixerNode, format: format)
        self.format = format
        return format
    }

    private static func tone(format: AVAudioFormat, notes: [Double], noteLength: Double) -> AVAudioPCMBuffer? {
        let perNote = Int(noteLength * sampleRate)
        let fade = Int(0.008 * sampleRate)
        return buffer(format: format, seconds: noteLength * Double(notes.count)) { frame in
            let note = min(frame / perNote, notes.count - 1)
            let position = frame - note * perNote
            // A short ramp at both ends of a note: no click.
            let envelope = min(1, Double(position) / Double(fade), Double(perNote - position) / Double(fade))
            let phase = 2 * Double.pi * notes[note] * Double(position) / sampleRate
            return Float(0.25 * envelope * sin(phase))
        }
    }

    private static func buffer(format: AVAudioFormat, seconds: Double, fill: (Int) -> Float) -> AVAudioPCMBuffer? {
        let frames = AVAudioFrameCount(seconds * sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
            let channel = buffer.floatChannelData?[0]
        else { return nil }
        buffer.frameLength = frames
        for frame in 0..<Int(frames) { channel[frame] = fill(frame) }
        return buffer
    }
}

/// The audio side of a walk (ADR 0023): carries out `WalkingCoordinator.Output` and
/// reports back with `speechFinished`, `heard` and `button`.
///
/// ## Audio session
/// Held from `start()` to `stop()`:
/// - category `.playAndRecord`: the app speaks and listens in turns without switching
///   categories (a switch would drop the Bluetooth route each time);
/// - mode `.voiceChat` (`sessionMode`): the system's processing for two-way speech;
/// - `.allowBluetoothHFP`: a headset's microphone is used; `.defaultToSpeaker`: without
///   headphones the app is heard from the speaker, not the earpiece;
/// - not mixable: the app becomes the Now Playing app, so the headphone button reaches
///   it, and other audio stops for the walk.
/// `VoiceRecognizer.externalMicrophone` keeps the dictation code from changing or
/// deactivating this session and from opening a microphone of its own: the walk's is
/// open from start to end (`WalkingKeepAlive.microphone`, ADR 0026).
///
/// ## Never stuck
/// Every `speak` is answered with exactly one `speechFinished` and every `listen` with
/// exactly one `heard`, also when the synthesizer or the recogniser fails or an
/// interruption (a phone call) cuts in. Answers are delivered on the next main-queue turn,
/// never from inside `perform`.
///
/// Nothing that is spoken or heard is logged.
@MainActor
final class WalkingAudio: NSObject {
    enum Activity: Equatable {
        case idle
        case speaking
        case listening
    }

    /// `.voiceChat` rather than `.default` with voice processing on an input node: the
    /// latter needs microphone and playback in one engine, and the microphone is the
    /// dictation code's own engine.
    private static let sessionMode = AVAudioSession.Mode.voiceChat

    /// `speechFinished`, `heard` and `button`, on the main actor.
    var onInput: ((WalkingCoordinator.Input) -> Void)?
    /// Lines for the walk's log (`WalkingDiagnostics`).
    var onLog: ((String) -> Void)?
    /// `activity`, `spokenText` or `problem` changed.
    var onChange: (() -> Void)?
    /// Coordinator agent id → voice identifier; agents without an entry, and the app's own
    /// words, use `WalkingVoiceCatalog.defaultVoice()`.
    var voices: [String: String] = [:]
    /// `walking_speech_rate`: a multiple of the normal pace.
    var speed = 1.0
    /// `walking_talk_over`: when talking stops a read-out.
    var talkOver = WalkingTalkOver.headphones

    /// `AVSpeechUtterance.rate` is not a multiple: its normal value is 0.5, and the pace
    /// grows much faster than the number above it. Roughly: 2 × is at 0.65.
    static func utteranceRate(speed: Double) -> Float {
        let normal = Double(AVSpeechUtteranceDefaultSpeechRate)
        let rate = speed >= 1 ? normal + (speed - 1) * 0.15 : normal * speed
        return Float(min(max(rate, Double(AVSpeechUtteranceMinimumSpeechRate)), Double(AVSpeechUtteranceMaximumSpeechRate)))
    }

    private(set) var activity = Activity.idle {
        didSet { if activity != oldValue { onChange?() } }
    }
    /// What is being spoken right now.
    private(set) var spokenText: String? {
        didSet { if spokenText != oldValue { onChange?() } }
    }
    /// Why listening or the audio did not work, for the walking screen. A system error
    /// description, never anything that was said.
    private(set) var problem: String? {
        didSet {
            guard problem != oldValue else { return }
            if let problem { onLog?("problem: \(problem)") }
            onChange?()
        }
    }
    /// When the microphone was asked for, to log how long it took to open.
    private var listenAsked = 0.0
    /// When the microphone was open.
    private var listenOpened = 0.0
    /// The microphone's levels of this listening, in hundredths, for the log.
    private var levels: [UInt8] = []

    private let synthesizer = AVSpeechSynthesizer()
    private let recognizer = VoiceRecognizer()
    private let keepAlive = WalkingKeepAlive()
    private var running = false
    /// A phone call (or Siri, an alarm) has the audio; nothing can be played or recorded.
    private var interrupted = false

    // Speaking
    private var utterance: AVSpeechUtterance?
    private var utteranceAgent: String?
    /// An utterance cut off by, or asked for during, an interruption: spoken (again) when
    /// the audio is back.
    private var held: (text: String, agent: String?)?

    // Listening
    private var window = 0.0
    private var listening: WalkingListening?
    private var transcript = VoiceTranscript()
    private var listenTimer: Task<Void, Never>?
    private var captureStarted = false
    /// The microphone is closed and the recogniser's last results are awaited.
    private var finishing = false
    /// The "listening" cue is played when the microphone is really open, not when the
    /// coordinator asks for it: loading the recogniser takes a moment, and what is said
    /// before it runs would be lost.
    private var listeningCuePending = false

    // Talk-over (ADR 0025): while the app speaks, the microphone and the recogniser run
    // already. A voice stops the read-out, and the listening that follows takes over
    // that microphone, so the words that stopped it are part of the message.
    /// A capture for talk-over was asked for; its events are the monitor's.
    private var monitoring = false
    /// Its microphone is open.
    private var monitorOpen = false
    private var monitorOpened = 0.0
    /// A voice was reported for the utterance being spoken; once is enough.
    private var monitorFired = false
    private var monitorGate = WalkingVoiceGate(run: 3)
    private var monitorTimer: Task<Void, Never>?

    private var observers: [any NSObjectProtocol] = []
    private var remoteTargets: [(command: MPRemoteCommand, target: Any)] = []
    /// Counts walks, so that a late deactivation of an ended walk cannot hit the next one.
    private static var generation = 0

    private static var now: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    // MARK: Start and stop

    /// Takes the audio session, starts the keep-alive engine and claims the headphone
    /// button. Throws when the session or the engine cannot be started.
    func start() throws {
        guard !running else { return }
        Self.generation += 1
        do {
            try configureSession()
            try keepAlive.start()
        } catch {
            keepAlive.stop()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            throw error
        }
        running = true
        interrupted = false
        synthesizer.delegate = self
        synthesizer.usesApplicationAudioSession = true
        recognizer.externalMicrophone = keepAlive.microphone
        recognizer.onEvent = { [weak self] event in self?.handle(event) }
        // The model is loaded before the microphone is wanted: otherwise the first words
        // after the button are lost while it loads.
        recognizer.prewarm(.en)
        observeAudio()
        claimRemoteCommands()
    }

    /// Ends everything: speech, listening, the engine, the headphone button, the session.
    /// No input follows.
    func stop() {
        guard running else { return }
        running = false
        onInput = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        releaseRemoteCommands()
        listenTimer?.cancel()
        listenTimer = nil
        listening = nil
        monitorTimer?.cancel()
        monitorTimer = nil
        monitoring = false
        monitorOpen = false
        recognizer.abort()
        recognizer.onEvent = nil
        utterance = nil
        held = nil
        synthesizer.stopSpeaking(at: .immediate)
        keepAlive.stop()
        spokenText = nil
        activity = .idle
        Self.deactivateSession(generation: Self.generation, retry: true)
    }

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord, mode: Self.sessionMode, options: [.allowBluetoothHFP, .defaultToSpeaker])
        try session.setActive(true, options: [])
    }

    /// Gives the session back, so that other apps' audio can resume. The microphone engine
    /// of a listening that was just aborted closes on its own queue; while it is still
    /// open the deactivation fails and is tried once more a moment later.
    private static func deactivateSession(generation: Int, retry: Bool) {
        guard generation == Self.generation else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            guard retry else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                MainActor.assumeIsolated { deactivateSession(generation: generation, retry: false) }
            }
        }
    }

    // MARK: Outputs

    func perform(_ output: WalkingCoordinator.Output) {
        guard running else { return }
        switch output {
        case .speak(let text, let agent): speak(text, agent: agent)
        case .stopSpeaking: stopSpeaking()
        case .listen(let window): listen(window: window)
        case .stopListening: finishListening(awaitWords: true)
        case .cue(.listening): listeningCuePending = true
        case .cue(let cue): keepAlive.play(cue)
        case .send: break
        }
    }

    private func deliver(_ input: WalkingCoordinator.Input) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.running else { return }
                self.onInput?(input)
            }
        }
    }

    // MARK: Speaking

    private func speak(_ text: String, agent: String?) {
        activity = .speaking
        spokenText = text
        guard !interrupted else {
            held = (text, agent)
            return
        }
        let utterance = AVSpeechUtterance(string: text)
        // A voice that was removed from the device since it was chosen: the default one.
        utterance.voice =
            WalkingVoiceCatalog.voice(identifier: agent.flatMap { voices[$0] }) ?? WalkingVoiceCatalog.defaultVoice()
        utterance.rate = Self.utteranceRate(speed: speed)
        self.utterance = utterance
        utteranceAgent = agent
        synthesizer.speak(utterance)
        startMonitor()
    }

    // MARK: Talk-over

    /// Headphones of any kind: the read-out is not in the microphone.
    private static var routeHasHeadphones: Bool {
        let private_: Set<AVAudioSession.Port> = [
            .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .usbAudio, .carAudio,
        ]
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains { private_.contains($0.portType) }
    }

    /// Opens the microphone for the utterance that just began, unless it is open already
    /// from the one before.
    private func startMonitor() {
        monitorFired = false
        monitorGate = WalkingVoiceGate(run: 3)
        // The first moments of an utterance are not judged: the gate first needs to
        // hear what the read-out alone sounds like in the microphone.
        monitorOpened = Self.now
        guard !monitoring else { return }
        guard talkOver == .always || (talkOver == .headphones && Self.routeHasHeadphones) else { return }
        monitoring = true
        monitorOpen = false
        transcript = VoiceTranscript()
        recognizer.startCapture(.en)
    }

    /// Closes the monitor's microphone without a word to anyone.
    private func stopMonitor() {
        guard monitoring else { return }
        monitoring = false
        monitorOpen = false
        monitorTimer?.cancel()
        monitorTimer = nil
        recognizer.abort()
        // Ready for the listening that may follow.
        recognizer.prewarm(.en)
    }

    private func handleMonitor(_ event: VoiceEvent) {
        switch event {
        case .captureStarted:
            monitorOpen = true
            monitorOpened = Self.now
            startMonitorTimer()
        case .recognized(let text, let isFinal):
            // Kept for the listening that takes this microphone over; not logged here:
            // on the speaker these may be the agent's words.
            transcript.apply(text, isFinal: isFinal)
        case .captureFailed(let detail):
            onLog?("talk-over · the recogniser failed: \(detail)")
            stopMonitor()
        default:
            // Ended or interrupted: the read-out goes on without talk-over.
            onLog?("talk-over · the microphone closed")
            stopMonitor()
        }
    }

    private func startMonitorTimer() {
        monitorTimer?.cancel()
        monitorTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self, self.monitoring, self.monitorOpen else { continue }
                guard self.activity == .speaking, !self.monitorFired, self.held == nil else { continue }
                let voice = self.monitorGate.isVoice(level: Double(self.recognizer.level))
                guard voice, Self.now - self.monitorOpened > 0.6 else { continue }
                self.monitorFired = true
                self.onLog?("talk-over · a voice while speaking")
                self.deliver(.talkOver)
            }
        }
    }

    /// The listening takes over the microphone that talk-over opened: nothing of what
    /// the user is saying is lost. `false` when there is none to take.
    private func adoptMonitor(window: Double) -> Bool {
        guard monitoring, monitorOpen, monitorFired else { return false }
        monitoring = false
        monitorOpen = false
        monitorTimer?.cancel()
        monitorTimer = nil
        let now = Self.now
        self.window = window
        listenAsked = now
        // The levels count at once: no tone is played into this microphone.
        listenOpened = now - 1
        listeningCuePending = false
        captureStarted = true
        finishing = false
        levels = []
        var listening = WalkingListening(window: window, time: now)
        listening.spoke(time: now)
        listening.heard(transcript.text, time: now)
        self.listening = listening
        activity = .listening
        onLog?("mic · kept open from the talk-over")
        startListenTimer()
        return true
    }

    private func stopSpeaking() {
        if held != nil {
            held = nil
            speechEnded()
        } else if utterance != nil, synthesizer.isSpeaking {
            // `didCancel` follows.
            synthesizer.stopSpeaking(at: .immediate)
        } else if utterance != nil {
            // The synthesizer lost the utterance without a word to its delegate.
            utterance = nil
            speechEnded()
        }
    }

    /// The synthesizer finished or cancelled an utterance; only the current one counts.
    private func synthesizerEnded(_ id: ObjectIdentifier) {
        guard let utterance, ObjectIdentifier(utterance) == id else { return }
        self.utterance = nil
        speechEnded()
    }

    private func speechEnded() {
        guard activity == .speaking else { return }
        spokenText = nil
        activity = .idle
        deliver(.speechFinished)
        // After the answer to `speechFinished` (delivered just before this): the next
        // read-out keeps the monitor, a listening takes it over or replaces it. With
        // neither, the microphone must not stay open.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.running, self.activity == .idle else { return }
                self.stopMonitor()
            }
        }
    }

    // MARK: Listening

    private func listen(window: Double) {
        guard !interrupted else {
            listeningCuePending = false
            deliver(.heard(""))
            return
        }
        if adoptMonitor(window: window) { return }
        // A monitor nobody talked into: its microphone has heard the read-out (on the
        // speaker), so the listening gets a fresh one.
        stopMonitor()
        self.window = window
        listenAsked = Self.now
        onLog?("mic · asking the recogniser to start")
        transcript = VoiceTranscript()
        listening = nil
        captureStarted = false
        finishing = false
        levels = []
        activity = .listening
        recognizer.startCapture(.en)
    }

    private func handle(_ event: VoiceEvent) {
        guard running else { return }
        if monitoring {
            handleMonitor(event)
            return
        }
        guard activity == .listening else { return }
        switch event {
        case .captureStarted:
            onLog?(String(format: "mic · open after %.2f s", Self.now - listenAsked))
            captureStarted = true
            listenOpened = Self.now
            problem = nil
            WalkingDiagnostics.shared.addRoute()
            if listeningCuePending {
                listeningCuePending = false
                keepAlive.play(.listening)
            }
            // The window counts from the moment the microphone is open.
            listening = WalkingListening(window: window, time: Self.now)
            startListenTimer()
        case .recognized(let text, let isFinal):
            onLog?("mic · \(isFinal ? "final" : "partial") “\(text)”")
            transcript.apply(text, isFinal: isFinal)
            if !finishing { listening?.heard(transcript.text, time: Self.now) }
        case .captureEnded:
            onLog?("mic · recogniser ended")
            transcript.sealVolatile()
            endListening(with: transcript.text)
        case .captureFailed(let detail):
            onLog?("mic · recogniser failed: \(detail)")
            problem = "Listening did not work. \(detail)"
            recognizer.abort()
            endListening(with: "")
            // Said aloud: on a walk nobody reads the screen. Not the detail.
            deliver(.notice("The microphone did not open. Press the button to try again."))
        case .interrupted:
            // A route change (headphones gone): what was said so far counts.
            onLog?("mic · interrupted by the system")
            finishListening(awaitWords: true)
        default:
            onLog?("mic · event \(event)")
        }
    }

    private func startListenTimer() {
        listenTimer?.cancel()
        listenTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self, self.listening != nil, !self.finishing else { continue }
                let now = Self.now
                // Not in the first moments: the "listening" tone is in the microphone too.
                if now - self.listenOpened > 0.5 {
                    let level = Double(self.recognizer.level)
                    self.listening?.sound(level: level, time: now)
                    self.levels.append(UInt8(min(max(level * 100, 0), 99)))
                }
                guard let listening = self.listening, listening.result(time: now) != nil else { continue }
                self.onLog?(
                    listening.heardVoice || !self.transcript.isEmpty
                        ? "mic · silence after the voice (or the longest length)" : "mic · no voice within the window")
                // A voice without words yet: the recogniser gets to finish it.
                self.finishListening(awaitWords: listening.heardVoice)
            }
        }
    }

    /// Closes the microphone. The recogniser then finalises what it heard and
    /// `captureEnded` brings the transcript (`VoiceRecognizer` enforces a time-out).
    ///
    /// - Parameter awaitWords: also when no word has arrived yet. The recogniser's first
    ///   result comes a second or two after the words: someone who says a short sentence
    ///   and presses the button at once has been heard, but nothing is here yet. `false`
    ///   for a window that ran out in silence: the listening is over at once.
    private func finishListening(awaitWords: Bool) {
        guard activity == .listening, !finishing else { return }
        if let summary = recognizer.microphoneSummary {
            onLog?(String(format: "mic · %d buffers from the microphone, loudest level %.2f", summary.buffers, summary.loudest))
        }
        if !levels.isEmpty {
            // How loud it was, not what was said: to tune what counts as a voice.
            let trace = levels.suffix(400).map(String.init).joined(separator: " ")
            onLog?("mic · levels in hundredths, ten a second from 0.5 s: \(trace)")
            levels = []
        }
        if captureStarted, awaitWords || !transcript.isEmpty {
            finishing = true
            recognizer.finishCapture()
        } else {
            recognizer.abort()
            endListening(with: "")
        }
    }

    private func endListening(with text: String) {
        guard activity == .listening else { return }
        listenTimer?.cancel()
        listenTimer = nil
        listening = nil
        listeningCuePending = false
        activity = .idle
        deliver(.heard(text))
        // Ready for the next time (a no-op while a capture is still being closed; the
        // next read-out asks again).
        recognizer.prewarm(.en)
    }

    // MARK: Interruptions and route changes

    private func observeAudio() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        observers.append(
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) {
                [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                MainActor.assumeIsolated {
                    if raw == AVAudioSession.InterruptionType.began.rawValue {
                        self?.interruptionBegan()
                    } else {
                        self?.resumeAudio()
                    }
                }
            })
        // After a reset the session and every engine are gone.
        observers.append(
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    self?.interruptionBegan()
                    self?.resumeAudio()
                }
            })
        // "Interruption ended" is not always sent (a call that was declined on another
        // device): coming to the foreground is the second chance.
        observers.append(
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.resumeAudio() }
            })
        // A route change (headphones unplugged or connected) stops the engine: the
        // silence must be started again, or the app is suspended in the next quiet minute.
        observers.append(
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: keepAlive.engine, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.engineConfigurationChanged() }
            })
    }

    private func interruptionBegan() {
        guard running, !interrupted else { return }
        onLog?("audio · interruption began")
        interrupted = true
        stopMonitor()
        if activity == .listening {
            recognizer.abort()
            endListening(with: "")
        }
        if utterance != nil, let text = spokenText {
            // Said again from its beginning when the audio is back.
            held = (text, utteranceAgent)
            utterance = nil
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    /// Takes the session again and carries on. Called when an interruption ended and when
    /// the app comes to the foreground; does nothing unless an interruption is on.
    private func resumeAudio() {
        guard running, interrupted else { return }
        do {
            try configureSession()
            try keepAlive.start()
        } catch {
            // Still taken (the call goes on): the next notification tries again.
            problem = "The audio is used by something else. Walking mode carries on when it is free."
            return
        }
        interrupted = false
        problem = nil
        onLog?("audio · resumed after the interruption")
        if let held {
            self.held = nil
            speak(held.text, agent: held.agent)
        }
    }

    private func engineConfigurationChanged() {
        guard running, !interrupted else { return }
        onLog?("audio · route or format changed")
        WalkingDiagnostics.shared.addRoute()
        do {
            try keepAlive.start()
        } catch {
            problem = "The audio could not be started again after the audio route changed."
        }
    }

    // MARK: Headphone button and Now Playing

    private func claimRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        let fire: @Sendable () -> Void = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.running else { return }
                    self.onInput?(.button)
                }
            }
        }
        for command in [center.togglePlayPauseCommand, center.playCommand, center.pauseCommand] {
            command.isEnabled = true
            remoteTargets.append((command, command.addTarget(handler: Self.buttonHandler(fire))))
        }
        center.nextTrackCommand.isEnabled = false
        center.previousTrackCommand.isEnabled = false

        let info = MPNowPlayingInfoCenter.default()
        info.nowPlayingInfo = [
            MPMediaItemPropertyTitle: "Walking mode",
            MPMediaItemPropertyArtist: "Moshammer",
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
        ]
        info.playbackState = .playing
    }

    /// Built outside the main actor: the system may call the handler on any thread.
    private nonisolated static func buttonHandler(
        _ fire: @escaping @Sendable () -> Void
    ) -> (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        { _ in
            fire()
            return .success
        }
    }

    private func releaseRemoteCommands() {
        for (command, target) in remoteTargets { command.removeTarget(target) }
        remoteTargets = []
        let info = MPNowPlayingInfoCenter.default()
        info.nowPlayingInfo = nil
        info.playbackState = .stopped
    }
}

extension WalkingAudio: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        self.ended(ObjectIdentifier(utterance))
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        self.ended(ObjectIdentifier(utterance))
    }

    private nonisolated func ended(_ id: ObjectIdentifier) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.synthesizerEnded(id) }
        }
    }
}
#endif
