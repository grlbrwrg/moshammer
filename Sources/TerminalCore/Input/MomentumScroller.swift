/// Momentum after a scroll gesture ends: the content keeps moving with the
/// finger's last velocity and slows down exponentially, like `UIScrollView`.
///
/// Pure and deterministic; the caller supplies times (seconds, any monotonic
/// clock) and feeds the returned deltas into the normal scroll path
/// (`InputController.scrollChanged`), so momentum behaves the same in every
/// scroll mode.
public struct MomentumScroller: Sendable {
    public struct Configuration: Hashable, Sendable {
        /// Fraction of the velocity that remains after one millisecond.
        /// 0.998 is `UIScrollView.DecelerationRate.normal`.
        public var decelerationRate: Double
        /// Release velocities below this (points per second) start no momentum.
        public var startVelocity: Double
        /// Momentum ends when the velocity falls below this (points per second).
        public var stopVelocity: Double
        /// Release velocities are clamped to this (points per second).
        public var maximumVelocity: Double

        public init(
            decelerationRate: Double = 0.998, startVelocity: Double = 120, stopVelocity: Double = 25,
            maximumVelocity: Double = 6000
        ) {
            self.decelerationRate = decelerationRate
            self.startVelocity = startVelocity
            self.stopVelocity = stopVelocity
            self.maximumVelocity = maximumVelocity
        }
    }

    public var configuration: Configuration
    private var initialVelocity: Double = 0
    private var startTime: Double = 0
    private var travelled: Double = 0
    public private(set) var isActive = false

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// Starts momentum with the finger's release velocity (points per second,
    /// same sign convention as the pan deltas). Returns false, and stays
    /// inactive, when the velocity is too small.
    @discardableResult
    public mutating func start(velocity: Double, at time: Double) -> Bool {
        let limit = configuration.maximumVelocity
        let clamped = min(max(velocity, -limit), limit)
        guard clamped.magnitude >= configuration.startVelocity, clamped.isFinite else {
            isActive = false
            return false
        }
        initialVelocity = clamped
        startTime = time
        travelled = 0
        isActive = true
        return true
    }

    /// The distance (points) to scroll since the previous call, or nil once
    /// the momentum has run out. The call that ends the momentum still
    /// returns the remaining distance.
    public mutating func advance(to time: Double) -> Double? {
        guard isActive else { return nil }
        let elapsed = max(0, time - startTime)
        // v(t) = v0 * k^t with t in seconds; distance is its integral.
        let logK = 1000 * _log(configuration.decelerationRate)
        let decay = _exp(logK * elapsed)
        let velocity = initialVelocity * decay
        var position = initialVelocity * (decay - 1) / logK
        if velocity.magnitude < configuration.stopVelocity {
            // Stop exactly where the velocity crosses the threshold.
            let endDecay = configuration.stopVelocity / initialVelocity.magnitude
            position = initialVelocity * (endDecay - 1) / logK
            isActive = false
        }
        let delta = position - travelled
        travelled = position
        return delta
    }

    /// Stops the momentum, for example when a finger touches down again.
    public mutating func cancel() {
        isActive = false
    }
}

#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif

private func _log(_ x: Double) -> Double { log(x) }
private func _exp(_ x: Double) -> Double { exp(x) }
