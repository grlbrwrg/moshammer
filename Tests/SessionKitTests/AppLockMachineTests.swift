import Synchronization
import Testing

@testable import SessionKit

/// A clock the test moves by hand.
final class ManualClock: Sendable {
    private let instant = Mutex(ContinuousClock.now)
    var now: ContinuousClock.Instant { instant.withLock { $0 } }
    func advance(_ duration: Duration) { instant.withLock { $0 = $0.advanced(by: duration) } }
}

@Suite struct AppLockMachineTests {
    private let clock = ManualClock()

    private func machine(enabled: Bool = true, timeout: Int = 60, available: Bool = true) -> AppLockMachine {
        let clock = self.clock
        return AppLockMachine(
            settings: AppLockSettings(enabled: enabled, timeoutSeconds: timeout),
            authenticationAvailable: available, now: { clock.now })
    }

    /// Launch, prompt, success.
    private func unlocked(timeout: Int = 60) -> AppLockMachine {
        var lock = machine(timeout: timeout)
        #expect(lock.didBecomeActive() == .authenticate)
        lock.authenticationFinished(success: true)
        #expect(!lock.isLocked)
        return lock
    }

    @Test func startsLockedAndAsksOnFirstActivation() {
        var lock = machine()
        #expect(lock.isLocked)
        #expect(lock.isCovered)
        #expect(lock.didBecomeActive() == .authenticate)
        #expect(lock.isAuthenticating)
        lock.authenticationFinished(success: true)
        #expect(!lock.isLocked)
        #expect(!lock.isCovered)
        #expect(!lock.isAuthenticating)
    }

    @Test func aFailedAttemptDoesNotPromptAgainByItself() {
        var lock = machine()
        #expect(lock.didBecomeActive() == .authenticate)
        // The system prompt makes the app inactive and active again.
        lock.willResignActive()
        #expect(lock.didBecomeActive() == nil)
        lock.authenticationFinished(success: false)
        #expect(lock.isLocked)
        lock.willResignActive()
        #expect(lock.didBecomeActive() == nil, "a cancelled prompt must not loop")
        // The Unlock button asks again.
        #expect(lock.unlockRequested() == .authenticate)
        #expect(lock.unlockRequested() == nil, "one prompt at a time")
        lock.authenticationFinished(success: true)
        #expect(!lock.isLocked)
        #expect(lock.unlockRequested() == nil)
    }

    @Test func anExpectedSystemPromptDoesNotCover() {
        var lock = unlocked()
        lock.systemPromptExpected(true)
        lock.willResignActive()  // iOS shows "Allow Paste"
        #expect(!lock.isCovered)
        #expect(lock.didBecomeActive() == nil)
        #expect(!lock.isCovered)
        // The expectation ends with that spell: the next inactivity covers again.
        lock.willResignActive()
        #expect(lock.isCovered)
    }

    @Test func goingToTheBackgroundDuringAnExpectedPromptStillCovers() {
        var lock = unlocked()
        lock.systemPromptExpected(true)
        lock.willResignActive()
        lock.didEnterBackground()
        #expect(lock.isCovered)
        _ = lock.didBecomeActive()
        lock.willResignActive()
        #expect(lock.isCovered)
    }

    @Test func aWithdrawnExpectationCoversAsUsual() {
        var lock = unlocked()
        lock.systemPromptExpected(true)
        lock.systemPromptExpected(false)  // the read returned without a prompt
        lock.willResignActive()
        #expect(lock.isCovered)
    }

    @Test func inactiveCoversWithoutLocking() {
        var lock = unlocked(timeout: 0)
        lock.willResignActive()
        #expect(lock.isCovered)
        #expect(!lock.isLocked)
        clock.advance(.seconds(3600))
        #expect(lock.didBecomeActive() == nil)
        #expect(!lock.isCovered)
        #expect(!lock.isLocked)
    }

    @Test func shortBackgroundStaysUnlocked() {
        var lock = unlocked(timeout: 60)
        lock.willResignActive()
        lock.didEnterBackground()
        #expect(lock.isCovered)
        clock.advance(.seconds(59))
        #expect(lock.didBecomeActive() == nil)
        #expect(!lock.isLocked)
        #expect(!lock.isCovered)
    }

    @Test func backgroundAtOrPastTheTimeoutLocks() {
        var lock = unlocked(timeout: 60)
        lock.willResignActive()
        lock.didEnterBackground()
        clock.advance(.seconds(60))
        #expect(lock.didBecomeActive() == .authenticate)
        #expect(lock.isLocked)
        #expect(lock.isCovered)
    }

    @Test func timeoutZeroLocksOnEveryReturnFromBackground() {
        var lock = unlocked(timeout: 0)
        lock.willResignActive()
        lock.didEnterBackground()
        #expect(lock.didBecomeActive() == .authenticate)
        lock.authenticationFinished(success: true)
        #expect(!lock.isLocked)
    }

    @Test func theBackgroundTimeCountsFromTheFirstBackgroundEvent() {
        var lock = unlocked(timeout: 60)
        lock.didEnterBackground()
        clock.advance(.seconds(50))
        lock.didEnterBackground()  // a duplicate must not restart the timer
        clock.advance(.seconds(20))
        #expect(lock.didBecomeActive() == .authenticate)
    }

    @Test func returningWhileStillLockedAsksAgain() {
        var lock = machine()
        #expect(lock.didBecomeActive() == .authenticate)
        lock.authenticationFinished(success: false)
        lock.willResignActive()
        lock.didEnterBackground()
        clock.advance(.seconds(1))
        #expect(lock.didBecomeActive() == .authenticate)
    }

    @Test func authenticationThatPassesThroughTheBackgroundDoesNotRelock() {
        // Result first, then the activation.
        var lock = machine(timeout: 0)
        #expect(lock.didBecomeActive() == .authenticate)
        lock.willResignActive()
        lock.didEnterBackground()
        lock.authenticationFinished(success: true)
        #expect(lock.didBecomeActive() == nil)
        #expect(!lock.isLocked)

        // Activation first, then the result.
        var other = machine(timeout: 0)
        #expect(other.didBecomeActive() == .authenticate)
        other.willResignActive()
        other.didEnterBackground()
        #expect(other.didBecomeActive() == nil, "the prompt is still up")
        other.authenticationFinished(success: true)
        #expect(!other.isLocked)
        #expect(!other.isCovered)
    }

    @Test func disabledNeverLocksButStillCoversWhileInactive() {
        var lock = machine(enabled: false, timeout: 0)
        #expect(!lock.isLocked)
        #expect(!lock.isEffective)
        #expect(lock.didBecomeActive() == nil)
        lock.willResignActive()
        #expect(lock.isCovered)
        lock.didEnterBackground()
        clock.advance(.seconds(1000))
        #expect(lock.didBecomeActive() == nil)
        #expect(!lock.isLocked)
        #expect(!lock.isCovered)
    }

    @Test func withoutDeviceAuthenticationItNeverLocks() {
        var lock = machine(enabled: true, timeout: 0, available: false)
        #expect(!lock.isLocked)
        #expect(!lock.isEffective)
        lock.didEnterBackground()
        #expect(lock.didBecomeActive() == nil)
        #expect(!lock.isLocked)
    }

    @Test func turningTheLockOffUnlocksAndOnTakesEffectAfterTheNextBackground() {
        var lock = machine()
        #expect(lock.isLocked)
        lock.update(settings: AppLockSettings(enabled: false, timeoutSeconds: 60), authenticationAvailable: true)
        #expect(!lock.isLocked)
        #expect(lock.didBecomeActive() == nil)

        lock.update(settings: AppLockSettings(enabled: true, timeoutSeconds: 0), authenticationAvailable: true)
        #expect(!lock.isLocked, "enabling does not lock the screen the user is looking at")
        lock.didEnterBackground()
        #expect(lock.didBecomeActive() == .authenticate)
        #expect(lock.isLocked)
    }

    @Test func aChangedTimeoutAppliesToTheCurrentBackgroundStay() {
        var lock = unlocked(timeout: 600)
        lock.didEnterBackground()
        clock.advance(.seconds(30))
        lock.update(settings: AppLockSettings(enabled: true, timeoutSeconds: 10), authenticationAvailable: true)
        #expect(lock.didBecomeActive() == .authenticate)
    }
}
