/// The touch on the mic key in push-to-talk mode (`voice.activation = "push_to_talk"`),
/// turned into what it means. Pure: times and points come in, the key bar only forwards
/// its touch events and runs one timer for `deadline`.
///
/// ```
/// idle ─down→ pending ─held `holdDelay` without leaving `moveSlop`→ holding ─up→ released
///                │ moved beyond the slop (a scroll), touch cancelled → abandoned    │
///                │ up before the delay → tapped                                    ├ up beyond
///                                                                                  │ `cancelDistance` → cancelled
///                                                                                  └ touch cancelled → lost
/// ```
/// - **Why a delay:** the key sits in a strip that scrolls sideways (ADR 0009). A finger
///   that goes down on it may be starting a scroll; the microphone must never open for
///   that. Only a finger that rests for `holdDelay` means "talk". From then on the touch
///   belongs to the key (`began`: the key bar stops the strip from scrolling).
/// - **Pre-warm:** `touched` is reported at once, so the recogniser can load its model
///   while the delay runs; `abandoned` and `tapped` mean it was not needed.
/// - **Slide to cancel:** while holding, a finger further than `cancelDistance` from where
///   it went down has the cancel armed (`cancelArmed(true)`, the panel says "Release to
///   cancel"); coming back disarms it. Lifting it armed discards the dictation.
public struct VoiceHoldGesture: Hashable, Sendable {
    public struct Configuration: Hashable, Sendable {
        /// The finger must rest this long before the microphone opens, seconds.
        public var holdDelay = 0.15
        /// Movement up to this far (points, any direction) is still "resting": the scroll
        /// view's own threshold for the start of a drag.
        public var moveSlop = 10.0
        /// Further than this from the touch-down point arms the cancel, points.
        public var cancelDistance = 60.0
        /// Coming back within `cancelDistance − cancelHysteresis` disarms it, so the hint
        /// does not flicker at the edge.
        public var cancelHysteresis = 12.0

        public init() {}
    }

    public enum Input: Hashable, Sendable {
        case down(x: Double, y: Double, time: Double)
        case moved(x: Double, y: Double, time: Double)
        case up(time: Double)
        /// The system or the scrolling strip took the touch away.
        case cancelled
        /// The timer for `deadline` fired.
        case tick(time: Double)
    }

    public enum Output: Hashable, Sendable {
        /// A finger is on the key: load what a dictation will need. Nothing is shown or heard.
        case touched
        /// It was a scroll, or the touch was taken away before the hold began.
        case abandoned
        /// It was a tap: push-to-talk does nothing but say "Hold to talk".
        case tapped
        /// The hold began: the touch is the key's now, and the dictation starts.
        case began
        case cancelArmed(Bool)
        /// Lifted: the dictation ends and is sent.
        case released
        /// Lifted with the cancel armed: the dictation is discarded.
        case cancelled
        /// The touch was taken away while holding (an alert, the app switcher).
        case lost
    }

    private enum State: Hashable, Sendable {
        case idle
        case pending(x: Double, y: Double, deadline: Double)
        case holding(x: Double, y: Double, armed: Bool)
        /// The touch is still down but no longer ours (it became a scroll).
        case ignoring
    }

    public var configuration: Configuration
    private var state = State.idle

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// When to send `.tick`: the end of the hold delay, while a touch is waiting for it.
    public var deadline: Double? {
        if case .pending(_, _, let deadline) = state { return deadline }
        return nil
    }

    /// The hold has begun and the finger is still down.
    public var isHolding: Bool {
        if case .holding = state { return true }
        return false
    }

    public mutating func handle(_ input: Input) -> [Output] {
        switch (state, input) {
        case (_, .down(let x, let y, let time)):
            // A new touch while one is tracked cannot happen (the key is exclusive); if it
            // does, the old one ends cleanly first.
            let ended = end(lost: true)
            state = .pending(x: x, y: y, deadline: time + configuration.holdDelay)
            return ended + [.touched]

        case (.pending(let x, let y, let deadline), .moved(let newX, let newY, let time)):
            if distance(x, y, newX, newY) > configuration.moveSlop {
                state = .ignoring
                return [.abandoned]
            }
            // A late timer must not turn a hold into a tap.
            return time >= deadline ? begin(x, y) : []

        case (.pending(let x, let y, let deadline), .tick(let time)):
            return time >= deadline ? begin(x, y) : []

        case (.pending, .up):
            state = .idle
            return [.tapped]

        case (.holding(let x, let y, let armed), .moved(let newX, let newY, _)):
            let away = distance(x, y, newX, newY)
            let limit = armed ? configuration.cancelDistance - configuration.cancelHysteresis : configuration.cancelDistance
            let nowArmed = away > limit
            guard nowArmed != armed else { return [] }
            state = .holding(x: x, y: y, armed: nowArmed)
            return [.cancelArmed(nowArmed)]

        case (.holding(_, _, let armed), .up):
            state = .idle
            return [armed ? .cancelled : .released]

        case (_, .cancelled):
            return end(lost: true)

        case (.ignoring, .up):
            state = .idle
            return []

        default:
            return []
        }
    }

    private mutating func begin(_ x: Double, _ y: Double) -> [Output] {
        state = .holding(x: x, y: y, armed: false)
        return [.began]
    }

    /// Ends whatever is tracked because the touch is gone.
    private mutating func end(lost: Bool) -> [Output] {
        defer { state = .idle }
        switch state {
        case .idle, .ignoring: return []
        case .pending: return [.abandoned]
        case .holding: return [.lost]
        }
    }

    private func distance(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) -> Double {
        let dx = x2 - x1
        let dy = y2 - y1
        return (dx * dx + dy * dy).squareRoot()
    }
}
