#if canImport(UIKit) && canImport(Speech)
import AVFoundation
import Speech
import Synchronization

/// The microphone level for the overlay's meter: written on the audio tap's thread, read
/// by a timer on the main thread. No actor hop per buffer.
final class VoiceLevelMeter: Sendable {
    private struct State {
        var level: Float = 0
        var loudest: Float = 0
        var buffers = 0
    }

    private let value = Mutex(State())

    /// 0 (silence) … 1 (loud).
    var level: Float { value.withLock { $0.level } }

    /// How many buffers the microphone delivered and the loudest level among them: tells a
    /// microphone that gave nothing, or only silence, from words that were not recognised.
    var summary: (buffers: Int, loudest: Float) { value.withLock { ($0.buffers, $0.loudest) } }

    /// The level of one more buffer from the microphone.
    func record(_ level: Float) {
        value.withLock {
            $0.level = level
            $0.loudest = max($0.loudest, level)
            $0.buffers += 1
        }
    }

    /// The microphone is closed: the meter shows nothing; `summary` stays.
    func rest() {
        value.withLock { $0.level = 0 }
    }
}

/// A microphone that someone else keeps open (walking mode, ADR 0026): its buffers go to
/// whoever listens right now, and to nobody otherwise.
///
/// iOS does not let an app start recording while it is in the background or the device is
/// locked. A walk is mostly that, so its microphone is opened once, at the start, and a
/// listening only plugs into it.
final class VoiceMicrophoneFeed: Sendable {
    private struct State {
        var sink: (@Sendable (AVAudioPCMBuffer) -> Void)?
        var owner = 0
    }

    private let state = Mutex(State())

    /// From the microphone's tap, on an audio thread.
    func deliver(_ buffer: AVAudioPCMBuffer) {
        let sink = state.withLock { $0.sink }
        sink?(buffer)
    }

    /// Buffers go to `sink` from now on. The number is for `disconnect`.
    func connect(_ sink: @escaping @Sendable (AVAudioPCMBuffer) -> Void) -> Int {
        state.withLock {
            $0.owner += 1
            $0.sink = sink
            return $0.owner
        }
    }

    /// Does nothing when someone else has connected since.
    func disconnect(_ owner: Int) {
        state.withLock {
            guard $0.owner == owner else { return }
            $0.sink = nil
        }
    }
}

enum VoiceAudioError: Error, LocalizedError {
    case noInput
    case converter

    var errorDescription: String? {
        switch self {
        case .noInput: "No microphone input is available."
        case .converter: "The microphone's audio format could not be converted."
        }
    }
}

/// The microphone side of a dictation: audio session, `AVAudioEngine` input tap, conversion
/// to the recogniser's format, and the hand-over into its input stream.
///
/// ## Threads
/// Not main-actor: activating an audio session and starting an engine can block for a
/// noticeable time. Every method runs on `queue` (serial), so a `start` and the `stop`
/// that follows it always run in that order, also when the dictation is cancelled while
/// it starts. The tap block runs on an audio thread of the engine; it touches only the
/// `TapProcessor` it captured.
///
/// ## Audio session (ADR 0012)
/// `.record` / `.measurement`, no Bluetooth-microphone option: the built-in microphone
/// (or a wired headset) is used, AirPods stay in their high-quality playback profile.
/// Recording pauses other apps' audio; deactivating with `notifyOthersOnDeactivation`
/// lets it resume.
final class VoiceAudioInput: @unchecked Sendable {
    private static let queue = DispatchQueue(label: "voice.audio", qos: .userInitiated)

    // All state below is touched on `queue` only.
    private var engine: AVAudioEngine?
    private var tapInstalled = false
    private var sessionActive = false
    private var stopped = false

    let meter = VoiceLevelMeter()

    /// Set during a walk (ADR 0023, 0026): walking mode holds the audio session and the
    /// open microphone for the whole walk, and this class only plugs into it. `nil`, the
    /// default, is dictation as described above.
    private let feed: VoiceMicrophoneFeed?
    private var feedOwner: Int?

    init(feed: VoiceMicrophoneFeed? = nil) {
        self.feed = feed
    }

    /// Opens the microphone and feeds `continuation` with buffers in `format`.
    func start(format: AVAudioFormat, continuation: AsyncStream<AnalyzerInput>.Continuation) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            Self.queue.async {
                do {
                    try self.startOnQueue(format: format, continuation: continuation)
                    done.resume()
                } catch {
                    self.stopOnQueue()
                    done.resume(throwing: error)
                }
            }
        }
    }

    /// Closes the microphone and gives the audio session back. Safe to call more than once
    /// and before `start` has run (which then does nothing).
    func stop() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            Self.queue.async {
                self.stopOnQueue()
                done.resume()
            }
        }
    }

    /// Whether the engine is still running (it stops itself when the audio route's
    /// configuration changes).
    func isRunning() async -> Bool {
        await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            Self.queue.async { done.resume(returning: self.feedOwner != nil || self.engine?.isRunning ?? false) }
        }
    }

    private func startOnQueue(format: AVAudioFormat, continuation: AsyncStream<AnalyzerInput>.Continuation) throws {
        guard !stopped else { throw CancellationError() }
        if let feed {
            let processor = FeedProcessor(to: format, continuation: continuation, meter: meter)
            feedOwner = feed.connect { buffer in processor.process(buffer) }
            return
        }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: [])
        // The start/stop cue is a haptic; without this, haptics are muted while recording.
        try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        try session.setActive(true, options: [])
        sessionActive = true

        // On a Bluetooth headset the first try can fail with an unspecified hardware error
        // (`'what'`, 2003329396): the route is still changing over to the headset's
        // microphone when the engine starts. A moment later it works, so it is tried
        // again, each time with a new engine, since the input's format changes with the
        // route. This queue is the audio's own; waiting on it holds up nothing else.
        var attempt = 0
        while true {
            do {
                try openEngine(format: format, continuation: continuation)
                return
            } catch let error as VoiceAudioError {
                throw error
            } catch {
                closeEngine()
                attempt += 1
                guard attempt < Self.startAttempts else { throw error }
                Thread.sleep(forTimeInterval: Self.startRetryDelay)
                guard !stopped else { throw CancellationError() }
            }
        }
    }

    private static let startAttempts = 4
    private static let startRetryDelay = 0.3

    private func openEngine(format: AVAudioFormat, continuation: AsyncStream<AnalyzerInput>.Continuation) throws {
        // Created after the session is active, so the input node has the route's format.
        let engine = AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else { throw VoiceAudioError.noInput }
        let processor = try TapProcessor(from: inputFormat, to: format, continuation: continuation, meter: meter)
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat, block: Self.tapBlock(processor))
        tapInstalled = true
        engine.prepare()
        try engine.start()
    }

    private func closeEngine() {
        if let engine {
            if tapInstalled { engine.inputNode.removeTap(onBus: 0) }
            if engine.isRunning { engine.stop() }
        }
        tapInstalled = false
        engine = nil
    }

    /// Built in a nonisolated static context: the block must not inherit any actor, it is
    /// called on an audio thread.
    private static func tapBlock(_ processor: TapProcessor) -> AVAudioNodeTapBlock {
        { buffer, _ in processor.process(buffer) }
    }

    private func stopOnQueue() {
        stopped = true
        if let feedOwner { feed?.disconnect(feedOwner) }
        feedOwner = nil
        closeEngine()
        meter.rest()
        if sessionActive {
            sessionActive = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}

/// For a microphone that stays open across route changes: the format of its buffers can
/// change (48 kHz built-in, 24 kHz Bluetooth headset), and the conversion follows it.
/// Called from one audio thread at a time.
private final class FeedProcessor: @unchecked Sendable {
    private let outputFormat: AVAudioFormat
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let meter: VoiceLevelMeter
    private var inputFormat: AVAudioFormat?
    private var processor: TapProcessor?

    init(to outputFormat: AVAudioFormat, continuation: AsyncStream<AnalyzerInput>.Continuation, meter: VoiceLevelMeter) {
        self.outputFormat = outputFormat
        self.continuation = continuation
        self.meter = meter
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        if inputFormat != buffer.format {
            inputFormat = buffer.format
            processor = try? TapProcessor(from: buffer.format, to: outputFormat, continuation: continuation, meter: meter)
        }
        processor?.process(buffer)
    }
}

/// Runs on the engine's tap thread: level, format conversion, hand-over.
///
/// The input stream is bounded (see `VoiceRecognizer`): if the recogniser falls behind,
/// buffers are dropped there instead of piling up.
private final class TapProcessor: @unchecked Sendable {
    private let converter: AVAudioConverter?
    private let outputFormat: AVAudioFormat
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let meter: VoiceLevelMeter

    init(
        from inputFormat: AVAudioFormat, to outputFormat: AVAudioFormat,
        continuation: AsyncStream<AnalyzerInput>.Continuation, meter: VoiceLevelMeter
    ) throws {
        self.outputFormat = outputFormat
        self.continuation = continuation
        self.meter = meter
        if inputFormat == outputFormat {
            converter = nil
        } else {
            guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
                throw VoiceAudioError.converter
            }
            // No priming: the first samples are slightly worse, but the stream's timing
            // does not drift from the source (as in Apple's SpeechAnalyzer sample).
            converter.primeMethod = .none
            self.converter = converter
        }
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        meter.record(Self.level(of: buffer))
        guard let converted = convert(buffer), converted.frameLength > 0 else { return }
        continuation.yield(AnalyzerInput(buffer: converted))
    }

    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let converter else { return buffer }
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return nil }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        return status == .error ? nil : output
    }

    /// RMS of the first channel, mapped from −50…−10 dBFS to 0…1.
    private static func level(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        let samples = UnsafeBufferPointer(start: channels[0], count: Int(buffer.frameLength))
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        let rms = (sum / Float(samples.count)).squareRoot()
        guard rms > 0 else { return 0 }
        let decibels = 20 * log10(rms)
        return min(max((decibels + 50) / 40, 0), 1)
    }
}
#endif
