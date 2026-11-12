import Testing

@testable import SessionKit

@Suite struct NetworkPathTrackerTests {
    private let t0 = ContinuousClock.now
    private let wifi = NetworkPathSnapshot(isSatisfied: true, interface: .wifi)
    private let cellular = NetworkPathSnapshot(isSatisfied: true, interface: .cellular)
    private let none = NetworkPathSnapshot.offline

    /// A tracker that already knows it is on Wi-Fi.
    private func onWifi() -> NetworkPathTracker {
        var tracker = NetworkPathTracker(settleTime: .milliseconds(700))
        #expect(tracker.update(wifi, now: t0) == .zero)
        #expect(tracker.settle(now: t0) == nil)
        return tracker
    }

    @Test func firstReportIsTakenAtOnce() {
        var tracker = NetworkPathTracker()
        #expect(tracker.update(none, now: t0) == .zero)
        #expect(tracker.settle(now: t0) == .offline)
        #expect(tracker.isOffline)

        var online = NetworkPathTracker()
        #expect(online.update(wifi, now: t0) == .zero)
        #expect(online.settle(now: t0) == nil, "starting with a network is no event")
        #expect(!online.isOffline)
    }

    @Test func repeatedIdenticalUpdatesAreIgnored() {
        var tracker = onWifi()
        #expect(tracker.update(wifi, now: t0 + .seconds(1)) == nil)
        #expect(tracker.settle(now: t0 + .seconds(5)) == nil)
    }

    @Test func losingTheNetworkIsReportedAfterTheSettleTime() {
        var tracker = onWifi()
        #expect(tracker.update(none, now: t0 + .seconds(1)) == .milliseconds(700))
        #expect(tracker.settle(now: t0 + .seconds(1) + .milliseconds(300)) == nil, "too early")
        #expect(!tracker.isOffline)
        #expect(tracker.settle(now: t0 + .seconds(1) + .milliseconds(700)) == .offline)
        #expect(tracker.isOffline)
        #expect(tracker.settle(now: t0 + .seconds(9)) == nil, "reported once")
    }

    @Test func satisfiedAfterUnsatisfiedProbes() {
        var tracker = onWifi()
        _ = tracker.update(none, now: t0)
        #expect(tracker.settle(now: t0 + .seconds(1)) == .offline)
        _ = tracker.update(wifi, now: t0 + .seconds(60))
        #expect(tracker.settle(now: t0 + .seconds(61)) == .online)
        #expect(!tracker.isOffline)
    }

    @Test func interfaceChangeProbesOnceAfterTheBurst() {
        var tracker = onWifi()
        // Wi-Fi → nothing → cellular within the settle time: one decision, no "offline".
        #expect(tracker.update(none, now: t0) == .milliseconds(700))
        #expect(tracker.update(cellular, now: t0 + .milliseconds(300)) == .milliseconds(700))
        #expect(tracker.settle(now: t0 + .milliseconds(700)) == nil, "the wait restarted")
        #expect(tracker.settle(now: t0 + .seconds(1)) == .online)
        #expect(tracker.settled == cellular)
    }

    @Test func flappingBackToTheSameNetworkStillProbes() {
        var tracker = onWifi()
        _ = tracker.update(none, now: t0)
        _ = tracker.update(wifi, now: t0 + .milliseconds(100))
        _ = tracker.update(none, now: t0 + .milliseconds(200))
        _ = tracker.update(wifi, now: t0 + .milliseconds(300))
        // Connections may have died in between.
        #expect(tracker.settle(now: t0 + .seconds(2)) == .online)
        #expect(tracker.settle(now: t0 + .seconds(3)) == nil)
    }

    @Test func flappingWhileOfflineStaysQuiet() {
        var tracker = NetworkPathTracker()
        _ = tracker.update(none, now: t0)
        #expect(tracker.settle(now: t0) == .offline)
        _ = tracker.update(wifi, now: t0 + .seconds(1))
        _ = tracker.update(none, now: t0 + .seconds(1) + .milliseconds(100))
        #expect(tracker.settle(now: t0 + .seconds(3)) == nil)
        #expect(tracker.isOffline)
    }

    @Test func anUnsatisfiedPathHasNoInterface() {
        #expect(NetworkPathSnapshot(isSatisfied: false, interface: .wifi, signature: "en0") == .offline)
    }

    /// Behind a VPN the interface kind may not change when the phone moves from Wi-Fi to
    /// cellular; the interface list does.
    @Test func aSignatureChangeAloneProbes() {
        var tracker = NetworkPathTracker()
        _ = tracker.update(NetworkPathSnapshot(isSatisfied: true, interface: .other, signature: "utun4,en0"), now: t0)
        #expect(tracker.settle(now: t0) == nil)
        let wait = tracker.update(
            NetworkPathSnapshot(isSatisfied: true, interface: .other, signature: "utun4,pdp_ip0"), now: t0 + .seconds(5))
        #expect(wait == .milliseconds(700))
        #expect(tracker.settle(now: t0 + .seconds(6)) == .online)
    }
}
