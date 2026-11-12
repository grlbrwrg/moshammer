import Testing

@testable import TerminalCore

@Suite struct OutputFrameLimiterTests {
    /// Draws whenever allowed on a display that ticks `hz` times a second; returns the frames.
    func frames(_ limiter: inout OutputFrameLimiter, hz: Double, seconds: Double, from start: Double = 0) -> Int {
        var drawn = 0
        let ticks = Int((seconds * hz).rounded())
        for tick in 0..<ticks {
            let time = start + Double(tick) / hz
            if limiter.mayDraw(at: time) {
                limiter.didDraw(at: time)
                drawn += 1
            }
        }
        return drawn
    }

    @Test func theDefaultIsThirtyFramesASecond() {
        var limiter = OutputFrameLimiter()
        #expect(limiter.framesPerSecond == 30)
        #expect(frames(&limiter, hz: 120, seconds: 1) == 30)
        var onSixty = OutputFrameLimiter()
        #expect(frames(&onSixty, hz: 60, seconds: 1) == 30)
    }

    @Test func otherLimitsOnBothDisplays() {
        var twenty = OutputFrameLimiter(framesPerSecond: 20)
        #expect(frames(&twenty, hz: 120, seconds: 1) == 20)
        var sixty = OutputFrameLimiter(framesPerSecond: 60)
        #expect(frames(&sixty, hz: 120, seconds: 1) == 60)
        var all = OutputFrameLimiter(framesPerSecond: 120)
        #expect(all.isUnlimited)
        #expect(frames(&all, hz: 120, seconds: 1) == 120)
    }

    @Test func theFirstFrameAfterAQuietMomentIsNotDelayed() {
        var limiter = OutputFrameLimiter()
        #expect(limiter.mayDraw(at: 10))
        limiter.didDraw(at: 10)
        #expect(!limiter.mayDraw(at: 10.008))
        #expect(!limiter.mayDraw(at: 10.025))
        #expect(limiter.mayDraw(at: 10.0333))
        #expect(limiter.mayDraw(at: 11))
    }

    @Test func aLocalInteractionLiftsTheLimitForAMoment() {
        var limiter = OutputFrameLimiter()
        limiter.didDraw(at: 5)
        limiter.localInteraction(at: 5.001)
        #expect(limiter.mayDraw(at: 5.008))
        #expect(frames(&limiter, hz: 120, seconds: 0.25, from: 5.001) == 30, "every tick of a quarter second")
        limiter.didDraw(at: 5.3)
        #expect(!limiter.mayDraw(at: 5.308))
    }

    @Test func valuesOutsideTheRangeAreClamped() {
        #expect(OutputFrameLimiter(framesPerSecond: 0).framesPerSecond == 10)
        #expect(OutputFrameLimiter(framesPerSecond: 500).framesPerSecond == 120)
        var limiter = OutputFrameLimiter()
        limiter.framesPerSecond = 3
        #expect(limiter.framesPerSecond == 10)
    }
}
