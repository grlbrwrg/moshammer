/// How a profile scrolls (ADR 0003: one fixed mode per profile, never
/// switched automatically). Mirrors the config's `ScrollMode` plus its
/// `up`/`down` actions.
public enum TerminalScrollMode: Hashable, Sendable {
    /// Mouse-wheel events at the finger's cell. Nothing is sent while the
    /// remote program has mouse reporting off (see `InputEffect.wheelUnavailable`).
    case wheel
    /// One action per step. Sent verbatim: sticky modifiers neither apply nor
    /// are consumed.
    case keys(up: TerminalAction, down: TerminalAction)
    /// The engine's local scrollback (`TerminalEngine.scrollViewport(byRows:)`).
    case scrollback
}

/// A profile's scroll settings.
public struct ScrollConfiguration: Hashable, Sendable {
    public var mode: TerminalScrollMode
    /// Finger travel in points per step in `wheel` and `keys` mode. In
    /// `scrollback` mode a step is one row and its distance is the cell
    /// height, so the text follows the finger (this value is the fallback
    /// when no cell height is known).
    public var pointsPerStep: Double
    /// Multiplier at and above `ScrollTranslator.fastVelocity`; 1.0 = linear.
    public var acceleration: Double
    /// Upper bound on steps produced by one pan event, so a single huge
    /// delta cannot flood the connection. Excess travel is dropped.
    public var maxStepsPerEvent: Int

    public init(mode: TerminalScrollMode = .wheel, pointsPerStep: Double = 20, acceleration: Double = 1.0, maxStepsPerEvent: Int = 50) {
        self.mode = mode
        self.pointsPerStep = pointsPerStep
        self.acceleration = acceleration
        self.maxStepsPerEvent = maxStepsPerEvent
    }
}

/// Turns vertical pan deltas into whole scroll steps. Pure and
/// deterministic: time is passed in.
///
/// - **Direction (natural scrolling, as everywhere on iOS):** moving the
///   finger *down* (positive `deltaY` in UIKit coordinates) reveals older
///   output, which is scrolling *up*. A positive result means "up": wheel up,
///   the `up` action, or `scrollViewport(byRows:)` with a negative count.
/// - **Fractions** of a step carry over between events of one gesture and are
///   dropped at `began`/`ended`. A direction reversal keeps the signed
///   remainder, so jitter around a step boundary cancels out.
/// - **Acceleration:** the delta is multiplied by
///   `1 + (acceleration - 1) * t`, where `t` ramps linearly from 0 at
///   `slowVelocity` to 1 at `fastVelocity` (points per second, measured
///   between consecutive events). With `acceleration = 1` scrolling is linear.
public struct ScrollTranslator: Sendable {
    /// Finger down = scroll up (towards older output). Documented constant;
    /// the sign convention above depends on it.
    public static let naturalScrolling = true
    /// Below this speed (points/s) no acceleration is applied.
    public static let slowVelocity = 300.0
    /// At and above this speed (points/s) the full `acceleration` applies.
    public static let fastVelocity = 1500.0

    public var configuration: ScrollConfiguration
    private var remainder = 0.0
    private var lastTime: Double?
    private var lastVelocity = 0.0

    public init(configuration: ScrollConfiguration) {
        self.configuration = configuration
    }

    /// Starts a gesture: drops any leftover fraction.
    public mutating func began(at time: Double) {
        remainder = 0
        lastTime = time
        lastVelocity = 0
    }

    /// Adds one pan delta and returns whole steps: positive = up (older
    /// output), negative = down.
    ///
    /// - Parameters:
    ///   - deltaY: vertical finger movement since the previous event, points,
    ///     positive downwards.
    ///   - time: event time in seconds (any monotonic clock).
    ///   - cellHeight: row height in points; used as the step distance in
    ///     `scrollback` mode.
    public mutating func changed(deltaY: Double, at time: Double, cellHeight: Double) -> Int {
        guard deltaY.isFinite, deltaY != 0 else { return 0 }
        if let lastTime, time > lastTime {
            lastVelocity = abs(deltaY) / (time - lastTime)
        }
        lastTime = time

        let signed = Self.naturalScrolling ? deltaY : -deltaY
        remainder += signed * multiplier(forVelocity: lastVelocity)

        let stepDistance = self.stepDistance(cellHeight: cellHeight)
        let whole = (remainder / stepDistance).rounded(.towardZero)
        remainder -= whole * stepDistance
        let limit = Double(max(1, configuration.maxStepsPerEvent))
        return Int(min(max(whole, -limit), limit))
    }

    /// Ends the gesture: drops any leftover fraction.
    public mutating func ended() {
        remainder = 0
        lastTime = nil
        lastVelocity = 0
    }

    /// The acceleration multiplier for a speed in points per second.
    public func multiplier(forVelocity velocity: Double) -> Double {
        let acceleration = configuration.acceleration > 0 ? configuration.acceleration : 1
        let t = min(max((velocity - Self.slowVelocity) / (Self.fastVelocity - Self.slowVelocity), 0), 1)
        return 1 + (acceleration - 1) * t
    }

    /// Finger travel per step in the current mode.
    public func stepDistance(cellHeight: Double) -> Double {
        if case .scrollback = configuration.mode, cellHeight > 0 { return cellHeight }
        return configuration.pointsPerStep > 0 ? configuration.pointsPerStep : 20
    }
}
