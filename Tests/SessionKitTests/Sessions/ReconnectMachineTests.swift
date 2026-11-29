import Testing
import Transport

@testable import SessionKit

@Suite struct ReconnectMachineTests {
    typealias Effect = ReconnectMachine.Effect

    private let t0 = ContinuousClock.now
    private func t(_ seconds: Double) -> ContinuousClock.Instant { t0 + .milliseconds(Int(seconds * 1000)) }

    /// A machine whose first connection succeeded at `t(0)`.
    private func connected(
        resumes: Bool = true, policy: ReconnectPolicy = ReconnectPolicy()
    ) -> ReconnectMachine {
        var machine = ReconnectMachine(policy: policy, resumesRemoteSession: resumes)
        #expect(machine.start(now: t0) == [.connect(.initial)])
        #expect(machine.phase == .connecting)
        #expect(machine.transportChanged(.connecting, now: t0).isEmpty)
        #expect(machine.transportChanged(.authenticating, now: t0).isEmpty)
        #expect(machine.transportChanged(.connected, now: t0) == [.cancelSchedule])
        #expect(machine.phase == .connected)
        return machine
    }

    private let lost = ConnectionState.disconnected(.connectionLost(detail: nil))
    private let refused = ConnectionState.failed(.connectionRefused)

    // MARK: First connection

    @Test func startOnlyOnce() {
        var machine = connected()
        #expect(machine.start(now: t(1)).isEmpty)
        #expect(machine.phase == .connected)
    }

    @Test func aFailedFirstConnectionIsNotRetried() {
        var machine = ReconnectMachine(resumesRemoteSession: true)
        _ = machine.start(now: t0)
        #expect(machine.transportChanged(refused, now: t(1)) == [.cancelSchedule])
        #expect(machine.phase == .needsUser(.failed(message: TransportError.connectionRefused.userMessage)))
        // Retry is interactive.
        #expect(machine.userRetry(now: t(2)) == [.cancelSchedule, .connect(.user)])
        #expect(machine.phase == .connecting)
    }

    // MARK: Backoff

    @Test func aLostConnectionReconnectsAtOnceThenBacksOff() {
        var machine = connected()
        // Held for a minute, then dropped: attempt 1 immediately.
        #expect(machine.transportChanged(lost, now: t(60)) == [.cancelSchedule, .connect(.automatic)])
        #expect(machine.phase == .reconnecting(attempt: 1))

        // Attempt 1 fails: wait 1 s, then attempt 2; then 2 s, 5 s, 10 s.
        var now = 60.0
        for (attempt, delay) in [(2, 1.0), (3, 2.0), (4, 5.0), (5, 10.0)] {
            #expect(machine.transportChanged(refused, now: t(now)) == [.schedule(.seconds(Int(delay)))])
            #expect(machine.phase == .waiting(nextAttempt: attempt, until: t(now + delay)))
            #expect(machine.timerFired(now: t(now + delay - 0.5)).isEmpty, "too early")
            now += delay
            #expect(machine.timerFired(now: t(now)) == [.cancelSchedule, .connect(.automatic)])
            #expect(machine.phase == .reconnecting(attempt: attempt))
        }

        // Success ends the streak.
        #expect(machine.transportChanged(.connected, now: t(now)) == [.cancelSchedule])
        #expect(machine.phase == .connected)
        #expect(machine.notice == nil, "a Zellij session resumes: nothing to say")
    }

    @Test func theLastDelayRepeatsAndThenTheMachineGivesUp() {
        let policy = ReconnectPolicy(delays: [.zero, .seconds(1)], maxAttempts: 3)
        #expect(policy.delay(beforeAttempt: 1) == .zero)
        #expect(policy.delay(beforeAttempt: 2) == .seconds(1))
        #expect(policy.delay(beforeAttempt: 9) == .seconds(1))
        #expect(ReconnectPolicy(delays: []).delay(beforeAttempt: 3) == .zero)

        var machine = connected(policy: policy)
        _ = machine.transportChanged(lost, now: t(60))  // attempt 1
        _ = machine.transportChanged(refused, now: t(60))  // wait for 2
        _ = machine.timerFired(now: t(61))
        _ = machine.transportChanged(refused, now: t(61))  // wait for 3
        _ = machine.timerFired(now: t(62))
        #expect(machine.phase == .reconnecting(attempt: 3))
        #expect(machine.transportChanged(refused, now: t(62)) == [.cancelSchedule])
        #expect(machine.phase == .needsUser(.gaveUp(message: TransportError.connectionRefused.userMessage)))
        #expect(machine.timerFired(now: t(100)).isEmpty)

        // The user, a return to the foreground or a network change start over.
        #expect(machine.foregrounded(now: t(200)) == [.cancelSchedule, .connect(.automatic)])
        #expect(machine.phase == .reconnecting(attempt: 1))
    }

    @Test func aConnectionThatDropsAtOnceKeepsCounting() {
        // A startup command that dies immediately must not loop without a pause.
        var machine = connected()
        _ = machine.transportChanged(lost, now: t(60))
        #expect(machine.phase == .reconnecting(attempt: 1))
        _ = machine.transportChanged(.connected, now: t(61))
        // Dropped after 2 s (< stableAfter): this is attempt 2, with its delay.
        #expect(machine.transportChanged(lost, now: t(63)) == [.schedule(.seconds(1))])
        #expect(machine.phase == .waiting(nextAttempt: 2, until: t(64)))
        _ = machine.timerFired(now: t(64))
        _ = machine.transportChanged(.connected, now: t(64))
        // This one held: the next loss starts at attempt 1 again.
        #expect(machine.transportChanged(lost, now: t(100)) == [.cancelSchedule, .connect(.automatic)])
        #expect(machine.phase == .reconnecting(attempt: 1))
    }

    // MARK: What is and is not reconnected

    @Test func remoteExitEndsTheSession() {
        var machine = connected()
        #expect(machine.transportChanged(.disconnected(.remoteClosed(exitStatus: 0)), now: t(5)) == [.cancelSchedule])
        #expect(machine.phase == .ended(exitStatus: 0))
        // Nothing brings it back but the user.
        #expect(machine.foregrounded(now: t(6)).isEmpty)
        #expect(machine.networkChanged(satisfied: true, now: t(7)).isEmpty)
        #expect(machine.timerFired(now: t(8)).isEmpty)
        #expect(machine.phase == .ended(exitStatus: 0))
        #expect(machine.userRetry(now: t(9)) == [.cancelSchedule, .connect(.user)])

        var failing = connected()
        _ = failing.transportChanged(.disconnected(.remoteClosed(exitStatus: 3)), now: t(5))
        #expect(failing.phase == .ended(exitStatus: 3))
    }

    @Test func aRemoteCloseWithoutExitStatusIsALostConnection() {
        // sshd killed, the program killed by a signal: not a normal exit.
        var machine = connected()
        #expect(
            machine.transportChanged(.disconnected(.remoteClosed(exitStatus: nil)), now: t(60))
                == [.cancelSchedule, .connect(.automatic)])
    }

    @Test func keepaliveTimeoutReconnects() {
        var machine = connected()
        #expect(
            machine.transportChanged(.disconnected(.keepaliveTimeout), now: t(60))
                == [.cancelSchedule, .connect(.automatic)])
    }

    @Test func ourOwnCloseIsNotALoss() {
        var machine = connected()
        #expect(machine.transportChanged(.disconnected(.closedByUser), now: t(5)).isEmpty)
        #expect(machine.transportChanged(.failed(.cancelled), now: t(5)).isEmpty)
        #expect(machine.phase == .connected)
    }

    @Test func authenticationFailureNeedsTheUser() {
        var machine = connected()
        _ = machine.transportChanged(lost, now: t(60))
        #expect(machine.transportChanged(.failed(.authenticationFailed), now: t(61)) == [.cancelSchedule])
        #expect(machine.phase == .needsUser(.authentication))
        // Not retried by timers, the network or the foreground.
        #expect(machine.timerFired(now: t(70)).isEmpty)
        #expect(machine.networkChanged(satisfied: true, now: t(71)).isEmpty)
        #expect(machine.foregrounded(now: t(72)).isEmpty)
        #expect(machine.phase == .needsUser(.authentication))
        // The tap on the chip: an interactive attempt, which may show the password prompt.
        #expect(machine.userRetry(now: t(80)) == [.cancelSchedule, .connect(.user)])
    }

    @Test func hostKeyProblemsAreNeverRetried() throws {
        let key = try #require(SSHHostKey(openSSH: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGgEyR5tQ1dXkXu0m8gW2S3vYF0h4dU1Jm4p8kq9J3wB"))
        let mismatch = HostKeyMismatch(host: "h", port: 22, presented: key, knownFingerprints: ["SHA256:x"])
        var machine = connected()
        _ = machine.transportChanged(lost, now: t(60))
        _ = machine.transportChanged(.failed(.hostKeyMismatch(mismatch)), now: t(61))
        #expect(machine.phase == .needsUser(.hostKeyMismatch))
        #expect(machine.foregrounded(now: t(62)).isEmpty)
        #expect(machine.networkChanged(satisfied: true, now: t(63)).isEmpty)

        var unknown = connected()
        _ = unknown.transportChanged(lost, now: t(60))
        _ = unknown.transportChanged(.failed(.hostKeyRejected(key)), now: t(61))
        #expect(unknown.phase == .needsUser(.hostKeyUnconfirmed))
    }

    @Test func configurationProblemsAreNotRetried() {
        var machine = connected()
        _ = machine.transportChanged(lost, now: t(60))
        _ = machine.transportChanged(.failed(.signingFailed(detail: nil)), now: t(61))
        #expect(machine.phase == .needsUser(.failed(message: TransportError.signingFailed(detail: nil).userMessage)))
    }

    @Test func statesOfAnOlderPhaseAreIgnored() {
        var machine = connected()
        _ = machine.transportChanged(.disconnected(.remoteClosed(exitStatus: 0)), now: t(5))
        // A late loss report after the end changes nothing.
        #expect(machine.transportChanged(lost, now: t(6)).isEmpty)
        #expect(machine.transportChanged(.connected, now: t(6)).isEmpty)
        #expect(machine.phase == .ended(exitStatus: 0))
    }

    // MARK: Plain shell

    @Test func aPlainShellSaysOnceThatItIsNew() {
        var machine = connected(resumes: false)
        #expect(machine.notice == nil, "the first connection is not a new shell")
        _ = machine.transportChanged(lost, now: t(60))
        _ = machine.transportChanged(.connected, now: t(61))
        #expect(machine.notice == .newShell)
        #expect(
            machine.phase.chip(notice: machine.notice, now: t(61))?.text == "New shell — the previous one ended")
        machine.clearNotice()
        #expect(machine.notice == nil)
        // Only once per session.
        _ = machine.transportChanged(lost, now: t(120))
        _ = machine.transportChanged(.connected, now: t(121))
        #expect(machine.notice == nil)
    }

    // MARK: Offline

    @Test func withoutANetworkRetriesPauseUntilItIsBack() {
        var machine = connected()
        #expect(machine.networkChanged(satisfied: false, now: t(50)).isEmpty, "connected: wait and see")
        #expect(machine.phase == .connected)
        #expect(machine.transportChanged(lost, now: t(60)) == [.cancelSchedule])
        #expect(machine.phase == .offline)
        #expect(machine.timerFired(now: t(70)).isEmpty)
        // Back: attempt 1 at once.
        #expect(machine.networkChanged(satisfied: true, now: t(90)) == [.cancelSchedule, .connect(.automatic)])
        #expect(machine.phase == .reconnecting(attempt: 1))
    }

    @Test func goingOfflineWhileWaitingStopsTheTimer() {
        var machine = connected()
        _ = machine.transportChanged(lost, now: t(60))
        _ = machine.transportChanged(refused, now: t(60))
        #expect(machine.phase == .waiting(nextAttempt: 2, until: t(61)))
        #expect(machine.networkChanged(satisfied: false, now: t(60.5)) == [.cancelSchedule])
        #expect(machine.phase == .offline)
        #expect(machine.timerFired(now: t(61)).isEmpty)
        // The backoff starts over on a new network.
        #expect(machine.networkChanged(satisfied: true, now: t(100)) == [.cancelSchedule, .connect(.automatic)])
        #expect(machine.phase == .reconnecting(attempt: 1))
    }

    @Test func anAttemptThatFailsWhileOfflineLandsInOffline() {
        var machine = connected()
        _ = machine.transportChanged(lost, now: t(60))
        #expect(machine.phase == .reconnecting(attempt: 1))
        #expect(machine.networkChanged(satisfied: false, now: t(60.2)).isEmpty, "the attempt fails by itself")
        #expect(machine.transportChanged(.failed(.hostUnreachable(detail: nil)), now: t(61)) == [.cancelSchedule])
        #expect(machine.phase == .offline)
    }

    // MARK: Network change

    @Test func aNetworkChangeProbesConnectedSessions() {
        var machine = connected()
        // After a change of network the old connection is usually gone: a new one races the
        // probe at once.
        #expect(
            machine.networkChanged(satisfied: true, now: t(30))
                == [.probe(timeout: .seconds(3)), .preconnect(after: .zero)])
        #expect(machine.probeFinished(alive: true, now: t(31)).isEmpty)
        #expect(machine.phase == .connected)
    }

    @Test func aFailedProbeReconnectsWithoutWaitingForTCP() {
        var machine = connected()
        _ = machine.networkChanged(satisfied: true, now: t(30))
        #expect(
            machine.probeFinished(alive: false, now: t(33)) == [.closeTransport, .cancelSchedule, .connect(.automatic)])
        #expect(machine.phase == .reconnecting(attempt: 1))
        // The answer of an older probe changes nothing.
        #expect(machine.probeFinished(alive: false, now: t(34)).isEmpty)
    }

    @Test func aNetworkChangeCutsTheWaitShort() {
        var machine = connected()
        _ = machine.transportChanged(lost, now: t(60))
        _ = machine.transportChanged(refused, now: t(60))
        _ = machine.timerFired(now: t(61))
        _ = machine.transportChanged(refused, now: t(61))
        #expect(machine.phase == .waiting(nextAttempt: 3, until: t(63)))
        #expect(machine.networkChanged(satisfied: true, now: t(61.5)) == [.cancelSchedule, .connect(.automatic)])
        #expect(machine.phase == .reconnecting(attempt: 3))
    }

    // MARK: Background and foreground

    @Test func nothingIsAttemptedInTheBackground() {
        var machine = connected()
        #expect(machine.backgrounded().isEmpty)
        // iOS suspends; the loss is noticed late or at once, either way: remembered only.
        #expect(machine.transportChanged(lost, now: t(60)) == [.cancelSchedule])
        #expect(machine.phase == .waiting(nextAttempt: 1, until: t(60)))
        #expect(machine.timerFired(now: t(61)).isEmpty)
        #expect(machine.networkChanged(satisfied: true, now: t(62)).isEmpty)
        // Back in the foreground: now.
        #expect(machine.foregrounded(now: t(600)) == [.cancelSchedule, .connect(.automatic)])
        #expect(machine.phase == .reconnecting(attempt: 1))
    }

    @Test func returningProbesSessionsThatStillLookConnected() {
        var machine = connected()
        _ = machine.backgrounded()
        #expect(
            machine.foregrounded(now: t(600), pausedFor: .seconds(600))
                == [.probe(timeout: .seconds(3)), .preconnect(after: .zero)])
        #expect(
            machine.probeFinished(alive: false, now: t(603)) == [.closeTransport, .cancelSchedule, .connect(.automatic)])
        // Ten minutes of connection count as stable: this is attempt 1.
        #expect(machine.phase == .reconnecting(attempt: 1))
    }

    @Test func backgroundPausesAWaitAndForegroundResumesIt() {
        var machine = connected()
        _ = machine.transportChanged(lost, now: t(60))
        _ = machine.transportChanged(refused, now: t(60))
        #expect(machine.backgrounded() == [.cancelSchedule])
        #expect(machine.timerFired(now: t(61)).isEmpty)
        #expect(machine.foregrounded(now: t(300)) == [.cancelSchedule, .connect(.automatic)])
        #expect(machine.phase == .reconnecting(attempt: 2))
    }

    @Test func returningWithoutANetworkShowsOffline() {
        var machine = connected()
        _ = machine.backgrounded()
        _ = machine.transportChanged(lost, now: t(60))
        _ = machine.networkChanged(satisfied: false, now: t(61))
        #expect(machine.foregrounded(now: t(300)) == [.cancelSchedule])
        #expect(machine.phase == .offline)
    }

    // MARK: Lock interaction

    /// The lock never blocks reconnecting, and reconnecting never asks for anything: every
    /// attempt the machine starts by itself is `.automatic` (no prompts), so nothing can
    /// appear above the lock cover. Only `start` and `userRetry` are interactive, and both
    /// need the user at the (unlocked) app.
    @Test func automaticAttemptsAreNeverInteractive() {
        var machine = connected()
        var effects: [Effect] = []
        effects += machine.backgrounded()
        effects += machine.transportChanged(lost, now: t(60))
        effects += machine.foregrounded(now: t(600))  // the app is still locked here
        effects += machine.transportChanged(refused, now: t(601))
        effects += machine.timerFired(now: t(602))
        effects += machine.transportChanged(.failed(.authenticationFailed), now: t(603))
        effects += machine.networkChanged(satisfied: true, now: t(604))
        let modes = effects.compactMap { effect -> ReconnectMachine.ConnectMode? in
            if case .connect(let mode) = effect { return mode }
            return nil
        }
        #expect(modes == [.automatic, .automatic])
        #expect(machine.phase == .needsUser(.authentication), "waits for the user instead of prompting")
    }

    // MARK: Restored sessions

    @Test func aRestoredSessionConnectsWithoutPromptsAndRetries() {
        var machine = ReconnectMachine(resumesRemoteSession: true, restored: true)
        #expect(machine.start(now: t0) == [.cancelSchedule, .connect(.automatic)])
        #expect(machine.phase == .reconnecting(attempt: 1))
        #expect(machine.transportChanged(refused, now: t(1)) == [.schedule(.seconds(1))])
    }

    @Test func aRestoredPlainShellSaysThatItIsNew() {
        var machine = ReconnectMachine(resumesRemoteSession: false, restored: true)
        _ = machine.start(now: t0)
        _ = machine.transportChanged(.connected, now: t(1))
        #expect(machine.notice == .newShell)
    }

    // MARK: Closing

    @Test func closingStopsEverything() {
        var machine = connected()
        _ = machine.transportChanged(lost, now: t(60))
        _ = machine.transportChanged(refused, now: t(60))
        #expect(machine.userClosed() == [.cancelSchedule, .closeTransport])
        #expect(machine.phase == .idle)
        #expect(machine.timerFired(now: t(61)).isEmpty)
        #expect(machine.foregrounded(now: t(62)).isEmpty)
    }

    // MARK: Texts

    @Test func chipTexts() throws {
        let now = t(10)
        #expect(SessionPhase.idle.chip(now: now) == nil)
        #expect(SessionPhase.connected.chip(now: now) == nil)
        #expect(SessionPhase.connecting.chip(now: now)?.text == "Connecting…")
        #expect(SessionPhase.reconnecting(attempt: 1).chip(now: now)?.text == "Reconnecting…")
        #expect(SessionPhase.reconnecting(attempt: 3).chip(now: now)?.text == "Reconnecting… (attempt 3)")
        #expect(SessionPhase.waiting(nextAttempt: 2, until: t(15)).chip(now: now)?.text == "Offline — retry in 5 s")
        #expect(SessionPhase.waiting(nextAttempt: 2, until: t(10.2)).chip(now: now)?.text == "Offline — retry in 1 s")
        #expect(SessionPhase.waiting(nextAttempt: 2, until: t(9)).chip(now: now)?.text == "Offline — retry in 1 s")
        #expect(SessionPhase.offline.chip(now: now)?.text == "Offline — waiting for network")
        #expect(SessionPhase.needsUser(.authentication).chip(now: now)?.text == "Authentication needed")
        #expect(SessionPhase.needsUser(.authentication).chip(now: now)?.tapRetries == true)
        #expect(SessionPhase.ended(exitStatus: 0).chip(now: now)?.text == "Session ended")
        #expect(SessionPhase.ended(exitStatus: 0).retryLabel == "Reopen")
        #expect(SessionPhase.ended(exitStatus: 2).cardMessage?.contains("exit status 2") == true)
        // The default startup command on a host without Zellij: say what to do about it.
        let notFound = try #require(SessionPhase.ended(exitStatus: 127).cardMessage)
        #expect(notFound.contains("was not found on the host"))
        #expect(notFound.contains("clear the startup command"))
        #expect(SessionPhase.ended(exitStatus: 126).cardMessage?.contains("could not be run") == true)
        #expect(SessionPhase.needsUser(.hostKeyMismatch).chip(now: now)?.tapRetries == false)
    }

    @Test func indicators() {
        #expect(SessionPhase.connecting.indicator == .connecting)
        #expect(SessionPhase.connected.indicator == .connected)
        #expect(SessionPhase.reconnecting(attempt: 2).indicator == .reconnecting)
        #expect(SessionPhase.offline.indicator == .disconnected)
        #expect(SessionPhase.ended(exitStatus: 0).indicator == .disconnected)
        #expect(SessionPhase.needsUser(.authentication).indicator == .failed)
        #expect(SessionPhase.needsUser(.authentication).isSettled)
        #expect(!SessionPhase.waiting(nextAttempt: 1, until: t0).isSettled)
    }
    // MARK: Sessions that survive without us (Mosh, `ResumeStrategy.resumeInPlace`)

    @Test func aGoneServerReconnectsAZellijSessionWithTheUsualBackoff() {
        var machine = connected(resumes: true)
        #expect(machine.remoteSessionEnded(.serverGone, now: t(60)) == [.cancelSchedule, .connect(.automatic)])
        #expect(machine.phase == .reconnecting(attempt: 1))
        // The new bootstrap fails: backoff, as for any lost connection.
        #expect(machine.transportChanged(refused, now: t(61)) == [.schedule(.seconds(1))])
        #expect(machine.timerFired(now: t(62)) == [.cancelSchedule, .connect(.automatic)])
        #expect(machine.transportChanged(.connected, now: t(63)) == [.cancelSchedule])
        #expect(machine.phase == .connected)
        #expect(machine.notice == nil)
    }

    @Test func aGoneServerEndsAPlainShell() {
        var machine = connected(resumes: false)
        #expect(machine.remoteSessionEnded(.serverGone, now: t(60)) == [.cancelSchedule])
        #expect(machine.phase == .remoteEnded(.serverGone))
        // Nothing brings it back by itself.
        #expect(machine.foregrounded(now: t(61)).isEmpty)
        #expect(machine.networkChanged(satisfied: true, now: t(62)).isEmpty)
        #expect(machine.timerFired(now: t(63)).isEmpty)
        // Reopen is the user's.
        #expect(machine.userRetry(now: t(64)) == [.cancelSchedule, .connect(.user)])
    }

    @Test func aGoneServerInTheBackgroundIsHandledOnReturn() {
        var machine = connected(resumes: true)
        _ = machine.backgrounded()
        #expect(machine.remoteSessionEnded(.serverGone, now: t(60)) == [.cancelSchedule])
        #expect(machine.phase == .waiting(nextAttempt: 1, until: t(60)))
        #expect(machine.foregrounded(now: t(90)) == [.cancelSchedule, .connect(.automatic)])
    }

    @Test func theRemoteProgramEndingEndsEitherKindOfSession() {
        for resumes in [true, false] {
            var machine = connected(resumes: resumes)
            #expect(machine.remoteSessionEnded(.programEnded, now: t(60)) == [.cancelSchedule])
            #expect(machine.phase == .remoteEnded(.programEnded))
            #expect(machine.phase.isSettled)
        }
    }

    @Test func aFailedResumeOfARestoredPlainShellEnds() {
        var machine = ReconnectMachine(resumesRemoteSession: false, restored: true)
        #expect(machine.start(now: t0) == [.cancelSchedule, .connect(.automatic)])
        #expect(machine.remoteSessionEnded(.serverGone, now: t(8)) == [.cancelSchedule])
        #expect(machine.phase == .remoteEnded(.serverGone))
    }

    @Test func remoteEndsOfSettledSessionsAreIgnored() {
        var machine = connected()
        _ = machine.userClosed()
        #expect(machine.remoteSessionEnded(.serverGone, now: t(1)).isEmpty)
        #expect(machine.phase == .idle)
    }

    @Test func aResumedRemoteSessionIsNotANewShell() {
        // Restored plain shell over SSH: a new shell, said once (see above). Over Mosh the
        // shell is the same one.
        var machine = ReconnectMachine(resumesRemoteSession: false, restored: true)
        _ = machine.start(now: t0)
        _ = machine.transportChanged(.connected, resumedRemoteSession: true, now: t(1))
        #expect(machine.phase == .connected)
        #expect(machine.notice == nil)
        // A later real reconnect still says it.
        _ = machine.transportChanged(lost, now: t(60))
        _ = machine.transportChanged(.connected, now: t(61))
        #expect(machine.notice == .newShell)
    }

    @Test func theUserCanReplaceAConnectedSession() {
        var machine = connected()
        #expect(machine.userRetry(now: t(5)).isEmpty, "Retry does nothing while connected")
        #expect(machine.userRestart(now: t(5)) == [.cancelSchedule, .connect(.user)])
        #expect(machine.phase == .connecting)
        #expect(machine.transportChanged(.connected, now: t(6)) == [.cancelSchedule])
    }

    // MARK: Link status → chip

    @Test func silenceIsShownWithoutDimmingAtFirst() {
        let now = t(100)
        func link(_ silentFor: Double?, network: Bool = true) -> SessionLinkState {
            SessionLinkState(silentSince: silentFor.map { t(100 - $0) }, networkAvailable: network)
        }
        let connected = SessionPhase.connected
        #expect(connected.chip(link: link(nil), now: now) == nil, "in contact: no chip")
        #expect(connected.chip(link: link(1), now: now) == nil, "too short to mention")

        let chip = connected.chip(link: link(12), now: now)
        #expect(chip?.text == "No contact for 12 s…")
        #expect(chip?.indicator == .reconnecting)
        #expect(chip?.isBusy == false && chip?.tapRetries == false)
        #expect(!link(12).isStale(now: now), "not dimmed yet")
        #expect(link(15).isStale(now: now))
        #expect(!link(29).offersRestart(now: now))
        #expect(link(30).offersRestart(now: now))
        #expect(!link(300, network: false).offersRestart(now: now), "no network: nothing to decide")

        #expect(connected.chip(link: link(99), now: now)?.text == "No contact for 99 s…")
        #expect(connected.chip(link: link(100), now: now)?.text == "No contact for 1 min…")
        #expect(SessionLinkState.format(.seconds(3 * 3600 + 5)) == "3 h")
        #expect(connected.chip(link: link(40, network: false), now: now)?.text == "No network — the session waits")

        // Silence outranks the other remarks; they outrank nothing.
        #expect(
            connected.chip(notice: .newShell, link: link(12), fallbackNotice: "x", now: now)?.text
                == "No contact for 12 s…")
        let fallback = connected.chip(notice: .newShell, link: nil, fallbackNotice: "Mosh unreachable — using SSH", now: now)
        #expect(fallback?.text == "Mosh unreachable — using SSH")
        #expect(fallback?.tapRetriesMosh == true)
        // The link only matters while connected.
        #expect(SessionPhase.connecting.chip(link: link(12), now: now)?.text == "Connecting…")
    }

    // MARK: Waking up (ADR 0011, change of 2026-11-11)

    @Test func aLiveSessionIsNeverReconnectingOnTheWayBackToTheForeground() {
        for away in [5.0, 60, 600, 36_000] {
            var machine = connected()
            #expect(machine.backgrounded().isEmpty)
            #expect(machine.phase == .connected)
            // The one thing asked for is a check of the transport, which a Mosh session
            // answers with a rebind (`SessionRuntime`); the phase does not move.
            #expect(machine.foregrounded(now: t(away)).first == .probe(timeout: machine.policy.probeTimeout))
            #expect(machine.phase == .connected)
            // In contact as far as anyone knows: no chip, and nothing dims the screen.
            let link = SessionLinkState(silentSince: nil, networkAvailable: true)
            #expect(machine.phase.chip(link: link, now: t(away)) == nil)
            #expect(!link.isStale(now: t(away)))
            #expect(machine.phase.isConnected)
        }
    }

    @Test func noNetworkIsSaidWithoutWaitingForSilence() {
        let connected = SessionPhase.connected
        let offline = SessionLinkState(silentSince: nil, networkAvailable: false, offlineSince: t(10))
        #expect(connected.chip(link: offline, now: t(11)) == nil, "a flap is not worth a chip")
        #expect(connected.chip(link: offline, now: t(12))?.text == "No network — the session waits")
        #expect(offline.nextChange(after: t(10)) == t(12))
        #expect(offline.nextChange(after: t(12)) == nil)
        #expect(!offline.isStale(now: t(100)), "the screen is as current as it can be")
        #expect(!offline.offersRestart(now: t(100)))
        // With a network the path monitor has nothing to say; only silence counts.
        let online = SessionLinkState(silentSince: nil, networkAvailable: true, offlineSince: t(10))
        #expect(online.offlineSince == nil)
        #expect(connected.chip(link: online, now: t(100)) == nil)
        // Silent and offline: the earlier of the two starts the chip.
        let both = SessionLinkState(silentSince: t(9), networkAvailable: false, offlineSince: t(10))
        #expect(both.nextChange(after: t(9)) == t(11))
        #expect(connected.chip(link: both, now: t(11))?.text == "No network — the session waits")
    }

    @Test func aSessionBroughtBackFromTheServerSaysResuming() {
        let first = SessionPhase.reconnecting(attempt: 1)
        #expect(first.chip(now: t(0))?.text == "Reconnecting…")
        let resuming = first.chip(resumingSince: t(0), now: t(1))
        #expect(resuming?.text == "Resuming…")
        #expect(resuming?.isBusy == true)
        #expect(resuming?.tapRetries == false)
        #expect(first.chip(resumingSince: t(0), now: t(2.9))?.text == "Resuming…")
        // After the grace period the ordinary chip of the phase.
        #expect(first.chip(resumingSince: t(0), now: t(3))?.text == "Reconnecting…")
        #expect(SessionPhase.reconnecting(attempt: 2).chip(resumingSince: t(0), now: t(1))?.text
            == "Reconnecting… (attempt 2)")
        #expect(SessionPhase.connected.chip(resumingSince: t(0), now: t(1)) == nil)
        #expect(SessionPhase.connecting.chip(resumingSince: t(0), now: t(1))?.text == "Connecting…")

        var restored = ReconnectMachine(resumesRemoteSession: false, restored: true)
        #expect(restored.isRestored)
        _ = restored.start(now: t0)
        #expect(restored.phase == .reconnecting(attempt: 1))
        _ = restored.transportChanged(.connected, resumedRemoteSession: true, now: t(1))
        #expect(!restored.isRestored)
        #expect(!ReconnectMachine(resumesRemoteSession: false).isRestored)
    }

    @Test func theLinkStateKnowsWhenItsAnswersChange() {
        let link = SessionLinkState(silentSince: t(0), networkAvailable: true)
        #expect(link.nextChange(after: t(0)) == t(2))
        #expect(link.nextChange(after: t(2)) == t(15))
        #expect(link.nextChange(after: t(20)) == t(30))
        #expect(link.nextChange(after: t(31)) == nil)
        #expect(SessionLinkState().nextChange(after: t(0)) == nil)
    }

    @Test func remoteEndTexts() {
        let gone = SessionPhase.remoteEnded(.serverGone)
        #expect(gone.chip(now: t0)?.text == "Session ended on the server")
        #expect(gone.retryLabel == "Reopen")
        #expect(gone.label == "Ended")
        #expect(gone.indicator == .disconnected)
        #expect(gone.cardMessage?.contains("Reopen") == true)
        #expect(SessionPhase.remoteEnded(.programEnded).chip(now: t0)?.text == "Session ended")
        #expect(SessionPhase.remoteEnded(.programEnded).cardMessage == "The remote program ended.")
    }
}
