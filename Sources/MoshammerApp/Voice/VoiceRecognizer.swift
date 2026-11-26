#if canImport(UIKit) && canImport(Speech)
import AVFoundation
import MoshammerConfig
import SessionKit
import Speech
import UIKit

/// On-device speech-to-text with the iOS 26 `SpeechAnalyzer` / `SpeechTranscriber` API and
/// the microphone (`VoiceAudioInput`). Performs the `VoiceMachine`'s effects and reports
/// back with `VoiceEvent`s; it decides nothing itself.
///
/// ## Privacy (ADR 0012)
/// - Recognition runs on the device. There is no fallback to `SFSpeechRecognizer` or any
///   server: a language without an on-device model is reported as not available.
/// - The only network use is the system's own download of a speech model
///   (`AssetInstallationRequest.downloadAndInstall()`), started after the user said yes.
/// - Transcripts and audio are never logged; error details are system error descriptions.
///
/// ## Epochs
/// Every command that starts something new, and `abort`, bumps `epoch`. Answers of older
/// work are dropped, so a cancelled check, download or capture can never report into a
/// newer one.
@MainActor
final class VoiceRecognizer {
    /// Events for the machine, on the main actor.
    var onEvent: ((VoiceEvent) -> Void)?

    /// Set by walking mode (ADR 0023, 0026), which holds the audio session and an open
    /// microphone for the whole walk: a capture then takes its audio from there and leaves
    /// session and microphone alone. `nil` (dictation): every capture sets up and gives
    /// back both itself.
    var externalMicrophone: VoiceMicrophoneFeed?

    /// Waiting this long for the recogniser's last results after the microphone stopped;
    /// then the tentative text is taken as it is.
    private static let finishTimeout = Duration.seconds(4)
    /// Buffers (of roughly 0.1 s) waiting for the recogniser before new ones are dropped.
    private static let inputBufferLimit = 100

    private struct Capture {
        let analyzer: SpeechAnalyzer
        let input: AsyncStream<AnalyzerInput>.Continuation
        let audio: VoiceAudioInput
    }

    /// A recogniser loaded ahead of a push-to-talk hold (`prewarm`): `nil` from the task when
    /// the model is not installed or could not be loaded.
    private struct Warm {
        let language: VoiceLanguage
        let task: Task<VoiceSpeech.CaptureSetup?, Never>
    }

    private var epoch = 0
    private var warm: Warm?
    private var capture: Capture?
    private var workTask: Task<Void, Never>?
    private var resultsTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var observers: [any NSObjectProtocol] = []

    /// The microphone level, 0…1, while listening.
    var level: Float { capture?.audio.meter.level ?? 0 }

    /// What the microphone delivered in the capture that is open (`VoiceLevelMeter.summary`).
    var microphoneSummary: (buffers: Int, loudest: Float)? { capture?.audio.meter.summary }

    // MARK: Pre-warm (push-to-talk)

    /// The microphone permission has been answered, one way or the other: asking for it
    /// shows no system prompt.
    var permissionKnown: Bool { AVAudioApplication.shared.recordPermission != .undetermined }

    /// A finger is on the mic key: loads the language's model into a fresh analyzer, so
    /// that a capture starting a moment later does not wait for it and the first words are
    /// not lost. Opens no microphone and no audio session, asks for nothing and downloads
    /// nothing: without the permission or the installed model it does nothing.
    func prewarm(_ language: VoiceLanguage) {
        guard capture == nil, AVAudioApplication.shared.recordPermission == .granted else { return }
        if warm?.language == language { return }
        discardPrewarm()
        let limit = Self.inputBufferLimit
        warm = Warm(
            language: language,
            task: Task {
                guard await VoiceSpeech.assetStatus(for: language) == .installed else { return nil }
                return try? await VoiceSpeech.makeCapture(for: language, bufferLimit: limit)
            })
    }

    /// The pre-warmed recogniser is not needed (the touch was a scroll or a tap).
    func discardPrewarm() {
        guard let warm else { return }
        self.warm = nil
        Task {
            guard let setup = await warm.task.value else { return }
            setup.input.finish()
            await setup.analyzer.cancelAndFinishNow()
        }
    }

    /// Hands the pre-warmed recogniser for `language` to a capture; one for another
    /// language is dropped.
    private func takeWarm(for language: VoiceLanguage) -> Warm? {
        guard let warm else { return nil }
        guard warm.language == language else {
            discardPrewarm()
            return nil
        }
        self.warm = nil
        return warm
    }

    // MARK: Permission

    /// The microphone is the only permission the SpeechAnalyzer path asks for.
    func requestPermission() {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            onEvent?(.permission(.granted))
        case .denied:
            onEvent?(.permission(.microphoneDenied))
        default:
            epoch += 1
            let token = epoch
            workTask = Task { [weak self] in
                let granted = await AVAudioApplication.requestRecordPermission()
                self?.deliver(.permission(granted ? .granted : .microphoneDenied), token)
            }
        }
    }

    // MARK: Model

    func prepare(_ language: VoiceLanguage) {
        epoch += 1
        let token = epoch
        workTask?.cancel()
        let warmTask = warm?.language == language ? warm?.task : nil
        workTask = Task { [weak self] in
            // A pre-warmed recogniser means the model is there: no second look needed.
            if let warmTask, await warmTask.value != nil {
                self?.deliver(.assets(.installed, language: language), token)
                return
            }
            let status = await VoiceSpeech.assetStatus(for: language)
            self?.deliver(.assets(status, language: language), token)
        }
    }

    func startDownload(_ language: VoiceLanguage) {
        epoch += 1
        let token = epoch
        workTask?.cancel()
        workTask = Task { [weak self] in
            do {
                try await VoiceSpeech.install(language) { [weak self] fraction in
                    Task { @MainActor in self?.deliver(.downloadProgress(fraction), token) }
                }
                self?.deliver(.downloadFinished, token)
            } catch {
                self?.deliver(.downloadFailed(detail: VoiceSpeech.describe(error)), token)
            }
        }
    }

    // MARK: Capture

    func startCapture(_ language: VoiceLanguage) {
        epoch += 1
        let token = epoch
        workTask?.cancel()
        let warm = takeWarm(for: language)
        workTask = Task { [weak self] in
            do {
                let setup: VoiceSpeech.CaptureSetup
                if let ready = await warm?.task.value {
                    setup = ready
                } else {
                    setup = try await VoiceSpeech.makeCapture(for: language, bufferLimit: Self.inputBufferLimit)
                }
                guard let self, token == self.epoch else {
                    setup.input.finish()
                    await setup.analyzer.cancelAndFinishNow()
                    return
                }
                let audio = VoiceAudioInput(feed: self.externalMicrophone)
                self.capture = Capture(analyzer: setup.analyzer, input: setup.input, audio: audio)
                self.collectResults(of: setup.transcriber, token: token)
                try await setup.analyzer.start(inputSequence: setup.stream)
                guard token == self.epoch else { return }
                try await audio.start(format: setup.format, continuation: setup.input)
                guard token == self.epoch else { return }
                self.observeAudio(token: token)
                self.deliver(.captureStarted, token)
            } catch {
                self?.deliver(.captureFailed(detail: VoiceSpeech.describe(error)), token)
            }
        }
    }

    private func collectResults(of transcriber: SpeechTranscriber, token: Int) {
        resultsTask?.cancel()
        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    // Terminal content from here on: never logged.
                    self?.deliver(.recognized(String(result.text.characters), isFinal: result.isFinal), token)
                }
                self?.resultsEnded(token)
            } catch is CancellationError {
                self?.resultsEnded(token)
            } catch {
                self?.deliver(.captureFailed(detail: VoiceSpeech.describe(error)), token)
            }
        }
    }

    /// The result stream is over (the analyzer finished): nothing more will come.
    private func resultsEnded(_ token: Int) {
        guard token == epoch else { return }
        // The analyzer cannot be used again; a new dictation gets a new one.
        releaseCapture(cancelAnalyzer: false)
        epoch += 1
        onEvent?(.captureEnded)
    }

    /// Stops the microphone and lets the recogniser finalise what it heard. `.captureEnded`
    /// follows when its result stream ends, or after `finishTimeout`.
    func finishCapture() {
        removeAudioObservers()
        guard let capture else {
            epoch += 1
            onEvent?(.captureEnded)
            return
        }
        let token = epoch
        Task {
            await capture.audio.stop()
            // The analyzer finishes only after its input ended.
            capture.input.finish()
            try? await capture.analyzer.finalizeAndFinishThroughEndOfInput()
        }
        timeoutTask?.cancel()
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: Self.finishTimeout)
            guard !Task.isCancelled, let self, token == self.epoch else { return }
            self.releaseCapture(cancelAnalyzer: true)
            self.epoch += 1
            self.onEvent?(.captureEnded)
        }
    }

    /// Asks the recogniser for what it has heard so far, as final results, while the
    /// capture goes on (walking mode's stop word, ADR 0027). Left alone it reports in
    /// bursts, seconds after the words. Nothing happens for audio it has reported already.
    func flush() {
        guard let capture else { return }
        Task { try? await capture.analyzer.finalize(through: nil) }
    }

    /// Stops everything in flight at once. No event follows.
    func abort() {
        epoch += 1
        workTask?.cancel()
        workTask = nil
        releaseCapture(cancelAnalyzer: true)
    }

    private func releaseCapture(cancelAnalyzer: Bool) {
        removeAudioObservers()
        timeoutTask?.cancel()
        timeoutTask = nil
        resultsTask?.cancel()
        resultsTask = nil
        guard let capture else { return }
        self.capture = nil
        Task {
            await capture.audio.stop()
            capture.input.finish()
            if cancelAnalyzer { await capture.analyzer.cancelAndFinishNow() }
        }
    }

    private func deliver(_ event: VoiceEvent, _ token: Int) {
        guard token == epoch else { return }
        onEvent?(event)
    }

    // MARK: Audio session events

    /// Interruptions (phone call, Siri, another app's recording), route changes (AirPods,
    /// headset) and a media-services reset end listening; the machine keeps the text.
    private func observeAudio(token: Int) {
        removeAudioObservers()
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        observers.append(
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) {
                [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                MainActor.assumeIsolated {
                    guard raw == AVAudioSession.InterruptionType.began.rawValue else { return }
                    self?.deliver(.interrupted(.audioSession), token)
                }
            })
        observers.append(
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) {
                [weak self] note in
                let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                MainActor.assumeIsolated {
                    let reason = raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
                    guard reason == .newDeviceAvailable || reason == .oldDeviceUnavailable else { return }
                    self?.deliver(.interrupted(.routeChange), token)
                }
            })
        observers.append(
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.deliver(.interrupted(.audioSession), token) }
            })
        // The engine stops itself when the hardware configuration changes under it.
        observers.append(
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.engineConfigurationChanged(token: token) }
            })
    }

    private func engineConfigurationChanged(token: Int) {
        guard token == epoch, let audio = capture?.audio else { return }
        Task { [weak self] in
            if await !audio.isRunning() { self?.deliver(.interrupted(.routeChange), token) }
        }
    }

    private func removeAudioObservers() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }
}

/// The Speech framework calls, off the main actor.
private enum VoiceSpeech {
    struct CaptureSetup: Sendable {
        let analyzer: SpeechAnalyzer
        let transcriber: SpeechTranscriber
        let stream: AsyncStream<AnalyzerInput>
        let input: AsyncStream<AnalyzerInput>.Continuation
        /// The format the recogniser wants its audio in.
        let format: AVAudioFormat
    }

    enum SetupError: Error, LocalizedError {
        case unsupportedLanguage
        case noAudioFormat

        var errorDescription: String? {
            switch self {
            case .unsupportedLanguage: "The language is not available for on-device recognition."
            case .noAudioFormat: "The speech model is not ready (no audio format)."
            }
        }
    }

    /// The recogniser's own locale for the language. `supportedLocale(equivalentTo:)` may
    /// answer with another region of the same language (de-AT → de-DE); a different
    /// language is not accepted.
    static func locale(for language: VoiceLanguage) async -> Locale? {
        let wanted = Locale(identifier: language.localeIdentifier)
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wanted),
            locale.language.languageCode?.identifier == language.languageCode
        else { return nil }
        return locale
    }

    /// Live dictation: tentative results while speaking, no alternatives, no timing
    /// attributes, no "etiquette" replacements (text goes out as recognised).
    static func transcriber(for locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
    }

    static func assetStatus(for language: VoiceLanguage) async -> VoiceAssetStatus {
        guard SpeechTranscriber.isAvailable else { return .unavailableOnDevice }
        guard let locale = await locale(for: language) else { return .unsupportedLanguage }
        let module = transcriber(for: locale)
        switch await AssetInventory.status(forModules: [module]) {
        case .unsupported:
            return .unsupportedLanguage
        case .installed:
            // An installed model must also be reserved for this app. Reserving one that is
            // reserved already is not an error; a real problem shows when capture starts.
            _ = try? await AssetInventory.reserve(locale: locale)
            return .installed
        case .supported, .downloading:
            return .needsDownload
        @unknown default:
            return .needsDownload
        }
    }

    /// Downloads and installs the language's model through the system. `progress` gets
    /// 0…1 about four times a second.
    static func install(_ language: VoiceLanguage, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard let locale = await locale(for: language) else { throw SetupError.unsupportedLanguage }
        let module = transcriber(for: locale)
        // `nil`: already installed (another app, or an earlier request, got it).
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else { return }
        let poll = Task {
            while !Task.isCancelled {
                progress(request.progress.fractionCompleted)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        defer { poll.cancel() }
        try await withTaskCancellationHandler {
            try await request.downloadAndInstall()
        } onCancel: {
            request.progress.cancel()
        }
        try Task.checkCancellation()
    }

    /// Recogniser, analyzer and input stream for one dictation, with the model loaded.
    static func makeCapture(for language: VoiceLanguage, bufferLimit: Int) async throws -> CaptureSetup {
        guard let locale = await locale(for: language) else { throw SetupError.unsupportedLanguage }
        let module = transcriber(for: locale)
        let analyzer = SpeechAnalyzer(modules: [module])
        // `nil` while the model is missing; the asset check ran before.
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw SetupError.noAudioFormat
        }
        // Loads the model now, so the first words are not lost while it warms up.
        try await analyzer.prepareToAnalyze(in: format)
        // Bounded: if the recogniser stalls, the newest audio is dropped, memory is not.
        let (stream, input) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(bufferLimit))
        return CaptureSetup(analyzer: analyzer, transcriber: module, stream: stream, input: input, format: format)
    }

    /// A system error as text: description, domain and code. Never transcript content.
    static func describe(_ error: any Error) -> String {
        if error is CancellationError { return "Cancelled." }
        let ns = error as NSError
        return "\(ns.localizedDescription) (\(ns.domain) \(ns.code))"
    }
}
#endif
