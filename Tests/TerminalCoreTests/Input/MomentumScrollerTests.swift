import TerminalCore
import Testing

@Suite struct MomentumScrollerTests {
    @Test func slowReleaseStartsNoMomentum() {
        var momentum = MomentumScroller()
        let started = momentum.start(velocity: 80, at: 0)
        #expect(!started)
        #expect(!momentum.isActive)
        let delta = momentum.advance(to: 0.1)
        #expect(delta == nil)
    }

    @Test func momentumDecaysAndEnds() {
        var momentum = MomentumScroller()
        let started = momentum.start(velocity: 1000, at: 10)
        #expect(started)
        var time = 10.0
        var deltas: [Double] = []
        while momentum.isActive {
            time += 1.0 / 60
            if let delta = momentum.advance(to: time) { deltas.append(delta) }
            #expect(deltas.count < 1000)
        }
        // Each step is smaller than the one before, all in the release direction.
        #expect(deltas.allSatisfy { $0 > 0 })
        #expect(zip(deltas, deltas.dropFirst()).allSatisfy { $0 > $1 })
        // Total distance is (v0 - vStop) / -ln(k): about 487 points here.
        let total = deltas.reduce(0, +)
        #expect(abs(total - 487) < 2)
        // About 1.8 seconds until the velocity is under 25 pt/s.
        #expect(abs((time - 10) - 1.84) < 0.05)
        let after = momentum.advance(to: time + 1)
        #expect(after == nil)
    }

    @Test func directionFollowsTheReleaseVelocity() {
        var momentum = MomentumScroller()
        momentum.start(velocity: -1000, at: 0)
        let delta = momentum.advance(to: 0.1) ?? 0
        #expect(delta < 0)
    }

    @Test func velocityIsClamped() {
        var fast = MomentumScroller()
        var limit = MomentumScroller()
        fast.start(velocity: 50_000, at: 0)
        limit.start(velocity: 6000, at: 0)
        let a = fast.advance(to: 0.05)
        let b = limit.advance(to: 0.05)
        #expect(a == b)
    }

    @Test func totalDistanceDoesNotDependOnTheFrameRate() {
        func total(step: Double) -> Double {
            var momentum = MomentumScroller()
            momentum.start(velocity: 2000, at: 0)
            var time = 0.0
            var sum = 0.0
            while momentum.isActive {
                time += step
                sum += momentum.advance(to: time) ?? 0
            }
            return sum
        }
        #expect(abs(total(step: 1.0 / 120) - total(step: 1.0 / 30)) < 0.001)
    }

    @Test func cancelStopsAtOnce() {
        var momentum = MomentumScroller()
        momentum.start(velocity: 2000, at: 0)
        _ = momentum.advance(to: 0.1)
        momentum.cancel()
        let delta = momentum.advance(to: 0.2)
        #expect(delta == nil)
    }
}
