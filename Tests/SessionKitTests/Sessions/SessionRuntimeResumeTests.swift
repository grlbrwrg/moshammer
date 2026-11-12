import Foundation
import MoshKit
import Synchronization
import TerminalCore
import Testing
import Transport

@testable import SessionKit

/// `SessionRuntime` with `ResumeStrategy.resumeInPlace`: a real `MoshSessionTransport`
/// over scripted legs. What an SSH session answers with a probe and a reconnect, a Mosh
/// session answers with a rebind.
@Suite struct SessionRuntimeResumeTests {
    /// One `MoshSessionTransport` per attempt, all on the same leg script and store.
    final class MoshScript: Sendable {
        struct Attempt: Sendable {
            let mode: ReconnectMachine.ConnectMode
            let transport: MoshSessionTransport
            let engine: GhosttyTerminalEngine
        }

        let legs: LegScript
        let store = makeSnapshotStore()
        let key = "session-1"
        let resumes: Bool
        private let attempts = Mutex<[Attempt]>([])
        /// The session stays on SSH (what the app does after a fallback, until "Retry Mosh").
        private let plainOnly = Mutex(false)
        let plainTransports = Recorder<FakeTransport>()

        init(legs: LegScript = LegScript(), resumes: Bool = true) {
            self.legs = legs
            self.resumes = resumes
        }

        var all: [Attempt] { attempts.withLock { $0 } }
        var modes: [ReconnectMachine.ConnectMode] { all.map(\.mode) }
        func setPlainOnly(_ value: Bool) { plainOnly.withLock { $0 = value } }

        var factory: SessionConnectionFactory {
            SessionConnectionFactory(resumeStrategy: .resumeInPlace) { [self] mode, size, callbacks in
                guard let engine = try? GhosttyTerminalEngine(cols: size.cols, rows: size.rows) else {
                    return .failure(.invalidConfiguration(detail: "engine"))
                }
                if plainOnly.withLock({ $0 }) {
                    let transport = FakeTransport()
                    plainTransports.append(transport)
                    return .success(
                        SessionConnection(
                            engine: engine,
                            pump: TerminalSessionPump(
                                engine: engine, transport: transport, initialSize: size, callbacks: callbacks)))
                }
                let transport = MoshSessionTransport(
                    legs: legs.legs, resumesRemoteSession: resumes, snapshots: store, snapshotKey: key,
                    snapshotInterval: .seconds(60))
                attempts.withLock { $0.append(Attempt(mode: mode, transport: transport, engine: engine)) }
                return .success(
                    SessionConnection(
                        engine: engine,
                        pump: TerminalSessionPump(
                            engine: engine, transport: transport, initialSize: size, callbacks: callbacks),
                        resumable: transport))
            }
        }
    }

    /// A clock the test moves.
    final class TestClock: Sendable {
        private let offset = Mutex(Duration.zero)
        private let start = ContinuousClock.now
        var now: ContinuousClock.Instant { start + offset.withLock { $0 } }
        func advance(_ duration: Duration) { offset.withLock { $0 += duration } }
    }

    private let quick = ReconnectPolicy(
        delays: [.zero, .milliseconds(30), .milliseconds(60)], maxAttempts: 4, stableAfter: .zero,
        probeTimeout: .milliseconds(200))

    private func runtime(_ script: MoshScript, restored: Bool = false, clock: TestClock? = nil) -> SessionRuntime {
        if let clock {
            return SessionRuntime(
                policy: quick, resumesRemoteSession: script.resumes, restored: restored, factory: script.factory,
                now: { clock.now })
        }
        return SessionRuntime(
            policy: quick, resumesRemoteSession: script.resumes, restored: restored, factory: script.factory)
    }

    private func connected(_ script: MoshScript, restored: Bool = false, clock: TestClock? = nil) async throws
        -> SessionRuntime
    {
        let runtime = runtime(script, restored: restored, clock: clock)
        runtime.start()
        try await eventually { runtime.phase == .connected }
        return runtime
    }

    // MARK: Roaming instead of reconnecting

    @Test func returningToTheForegroundRebindsAndKeepsTheConnection() async throws {
        let script = MoshScript()
        let runtime = try await connected(script)
        let leg = script.legs.bootstraps[0]
        let engine = runtime.snapshot.live?.engine

        runtime.backgrounded()
        runtime.foregrounded()
        try await eventually { leg.rebinds == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(runtime.phase == .connected)
        #expect(script.all.count == 1, "no new attempt")
        #expect(leg.closeCalls == 0, "nothing was torn down")
        #expect(runtime.snapshot.live?.engine === engine, "the same engine: scrollback and modes stay")
        #expect(runtime.snapshot.liveIsCurrent)
        #expect(runtime.resumeStrategy == .resumeInPlace)
    }

    @Test func aNetworkChangeRebinds() async throws {
        let script = MoshScript()
        let runtime = try await connected(script)
        let leg = script.legs.bootstraps[0]

        runtime.networkChanged(satisfied: false)
        try await Task.sleep(for: .milliseconds(50))
        #expect(runtime.phase == .connected, "no network is not the end of a Mosh session")
        #expect(leg.rebinds == 0)
        #expect(runtime.snapshot.link?.networkAvailable == false)

        runtime.networkChanged(satisfied: true)
        try await eventually { leg.rebinds == 1 }
        #expect(runtime.phase == .connected)
        #expect(script.all.count == 1)
        #expect(runtime.snapshot.link?.networkAvailable == true)
    }

    @Test func goingToTheBackgroundStoresASnapshot() async throws {
        let script = MoshScript()
        let runtime = try await connected(script)
        let leg = script.legs.bootstraps[0]
        leg.advance()
        #expect(await script.store.peek(script.key)?.hostState == 1)
        runtime.backgrounded()
        try await eventuallyAsync { await script.store.peek(script.key)?.hostState == 2 }
    }

    @Test func keystrokesKeepFlowingWhileTheServerIsSilent() async throws {
        let script = MoshScript()
        let runtime = try await connected(script)
        let leg = script.legs.bootstraps[0]
        leg.goSilent(for: .seconds(20))
        try await eventually { runtime.snapshot.link?.silentSince != nil }
        #expect(runtime.phase == .connected)
        runtime.snapshot.live?.pump.sendInput(Array("ls\n".utf8))
        try await eventually { leg.written == Array("ls\n".utf8) }
    }

    // MARK: Link status

    @Test func silenceShowsInTheSnapshotAndEndsWithContact() async throws {
        let clock = TestClock()
        let script = MoshScript()
        let runtime = try await connected(script, clock: clock)
        let leg = script.legs.bootstraps[0]
        #expect(runtime.snapshot.link == SessionLinkState(silentSince: nil, networkAvailable: true))

        leg.goSilent(for: .seconds(5))
        try await eventually { runtime.snapshot.link?.silentSince != nil }
        let link = try #require(runtime.snapshot.link)
        #expect(link.silence(now: clock.now) == .seconds(5))
        #expect(runtime.phase.chip(link: link, now: clock.now)?.text == "No contact for 5 s…")
        clock.advance(.seconds(7))
        #expect(runtime.phase.chip(link: link, now: clock.now)?.text == "No contact for 12 s…")
        #expect(!link.isStale(now: clock.now))
        clock.advance(.seconds(4))
        #expect(link.isStale(now: clock.now), "dimmed only after a while")

        leg.hearAgain()
        try await eventually { runtime.snapshot.link?.silentSince == nil }
        #expect(runtime.phase.chip(link: runtime.snapshot.link, now: clock.now) == nil)
    }

    @Test func theTimeSpentSuspendedDoesNotCountAsSilence() async throws {
        let clock = TestClock()
        let script = MoshScript()
        let runtime = try await connected(script, clock: clock)
        let leg = script.legs.bootstraps[0]

        runtime.backgrounded()
        clock.advance(.seconds(600))
        // The transport wakes up first and reports ten minutes of silence…
        leg.goSilent(for: .seconds(600))
        try await Task.sleep(for: .milliseconds(50))
        #expect(runtime.snapshot.link?.silentSince == nil, "nothing is shown while suspended")
        // …then the app is told that it is back.
        runtime.foregrounded()
        // On a loaded machine the transport's report can arrive only now; either way the
        // silence counts from the return.
        try await eventually { runtime.snapshot.link?.silentSince != nil }
        let link = try #require(runtime.snapshot.link)
        #expect(link.silence(now: clock.now) == .zero)
        #expect(runtime.phase.chip(link: link, now: clock.now) == nil, "no chip while the first answer is on its way")
        #expect(!link.isStale(now: clock.now))
        try await eventually { leg.rebinds == 1 }

        // No answer after all: now it shows, counted from the return.
        clock.advance(.seconds(4))
        #expect(runtime.phase.chip(link: link, now: clock.now)?.text == "No contact for 4 s…")
        leg.hearAgain()
        try await eventually { runtime.snapshot.link?.silentSince == nil }
    }

    @Test func silenceReportedAfterTheReturnCountsFromTheReturn() async throws {
        let clock = TestClock()
        let script = MoshScript()
        let runtime = try await connected(script, clock: clock)
        runtime.backgrounded()
        clock.advance(.seconds(600))
        runtime.foregrounded()
        clock.advance(.seconds(1))
        script.legs.bootstraps[0].goSilent(for: .seconds(601))
        try await eventually { runtime.snapshot.link?.silentSince != nil }
        #expect(runtime.snapshot.link?.silence(now: clock.now) == .seconds(1))
    }

    // MARK: Waking up (ADR 0011, change of 2026-11-11)

    @Test(arguments: [30, 600, 3600, 86_400])
    func returningAfterAnyTimeAwayShowsNothingAndTakesInputAtOnce(secondsAway: Int) async throws {
        let clock = TestClock()
        let script = MoshScript()
        let phases = Recorder<SessionPhase>()
        let box = Mutex<SessionRuntime?>(nil)
        let runtime = SessionRuntime(
            policy: quick, resumesRemoteSession: true, factory: script.factory,
            events: .init(onChange: { if let phase = box.withLock({ $0?.phase }) { phases.append(phase) } }),
            now: { clock.now })
        box.withLock { $0 = runtime }
        runtime.start()
        try await eventually { runtime.phase == .connected }
        let leg = script.legs.bootstraps[0]
        let engine = runtime.snapshot.live?.engine

        runtime.backgrounded()
        clock.advance(.seconds(secondsAway))
        runtime.foregrounded()

        // At once, before anything was heard from the server: connected, the same screen,
        // no chip, nothing that would dim it…
        var snapshot = runtime.snapshot
        #expect(snapshot.phase == .connected)
        #expect(snapshot.liveIsCurrent)
        #expect(snapshot.live?.engine === engine)
        #expect(snapshot.link == SessionLinkState(silentSince: nil, networkAvailable: true))
        #expect(snapshot.phase.chip(link: snapshot.link, now: clock.now) == nil)
        #expect(snapshot.link?.isStale(now: clock.now) == false)
        // …and a key typed now goes to the transport (which queues it for the server).
        snapshot.live?.pump.sendInput([120])
        try await eventually { leg.written == [120] }
        try await eventually { leg.rebinds == 1 }

        // Still nothing two seconds later: the transport says when the server is silent
        // (3 s after the wake-up, `docs/mosh.md`), nobody else guesses.
        clock.advance(.seconds(2))
        snapshot = runtime.snapshot
        #expect(snapshot.phase.chip(link: snapshot.link, now: clock.now) == nil)

        // The server did not answer the wake probe: the chip, with the silence since the
        // return, not since the app went away.
        clock.advance(.seconds(1))
        leg.goSilent(for: .seconds(3))
        try await eventually { runtime.snapshot.link?.silentSince != nil }
        snapshot = runtime.snapshot
        #expect(snapshot.phase == .connected)
        #expect(snapshot.phase.chip(link: snapshot.link, now: clock.now)?.text == "No contact for 3 s…")
        leg.hearAgain()
        try await eventually { runtime.snapshot.link?.silentSince == nil }

        // The whole time the session was `connected`: never "Reconnecting…".
        #expect(script.all.count == 1)
        #expect(leg.closeCalls == 0)
        #expect(!phases.values.contains { if case .reconnecting = $0 { true } else { false } })
        #expect(!phases.values.contains { if case .waiting = $0 { true } else { false } })
    }

    @Test func noNetworkOnTheWayBackIsSaidAfterAMomentCountedFromTheReturn() async throws {
        let clock = TestClock()
        let script = MoshScript()
        let runtime = try await connected(script, clock: clock)
        // The network went away while the app was in the background, long ago.
        runtime.backgrounded()
        runtime.networkChanged(satisfied: false)
        clock.advance(.seconds(900))
        #expect(runtime.snapshot.link?.offlineSince == nil, "nothing is shown while suspended")
        runtime.foregrounded()
        var snapshot = runtime.snapshot
        #expect(snapshot.phase == .connected)
        #expect(snapshot.phase.chip(link: snapshot.link, now: clock.now) == nil)
        clock.advance(.seconds(2))
        snapshot = runtime.snapshot
        #expect(snapshot.phase.chip(link: snapshot.link, now: clock.now)?.text == "No network — the session waits")
        #expect(snapshot.link?.isStale(now: clock.now) == false)
        // Back: nothing to say, and the transport is told to send from where it is now.
        runtime.networkChanged(satisfied: true)
        snapshot = runtime.snapshot
        #expect(snapshot.phase.chip(link: snapshot.link, now: clock.now) == nil)
        try await eventually { script.legs.bootstraps[0].rebinds >= 1 }
        #expect(runtime.phase == .connected)
    }

    @Test func aRestoredSessionSaysResumingUntilItIsBack() async throws {
        let clock = TestClock()
        let script = MoshScript(resumes: false)
        let lease = await script.store.takeOver(script.key)
        await script.store.save(MoshSnapshotStoreTests.snapshot(port: 60778), for: lease)
        await script.store.release(lease, delete: false)

        let seen = Recorder<SessionRuntime.Snapshot>()
        let box = Mutex<SessionRuntime?>(nil)
        let runtime = SessionRuntime(
            policy: quick, resumesRemoteSession: false, restored: true, factory: script.factory,
            events: .init(onChange: { if let snapshot = box.withLock({ $0?.snapshot }) { seen.append(snapshot) } }),
            now: { clock.now })
        box.withLock { $0 = runtime }
        runtime.start()
        try await eventually { runtime.phase == .connected }

        let first = try #require(seen.values.first)
        #expect(first.phase == .reconnecting(attempt: 1))
        #expect(first.resumingSince == clock.now)
        #expect(first.phase.chip(resumingSince: first.resumingSince, now: clock.now)?.text == "Resuming…")
        #expect(runtime.snapshot.resumingSince == nil)
        #expect(script.legs.resumedFrom.map(\.port) == [60778])

        // A session that was not restored, or reconnects later, does not say it.
        let fresh = SessionRuntime(policy: quick, resumesRemoteSession: false, factory: MoshScript().factory)
        fresh.start()
        #expect(fresh.snapshot.resumingSince == nil)
        fresh.close()
        runtime.close()
    }

    // MARK: The remote session is over

    @Test func aGoneServerStartsANewSessionForAZellijProfile() async throws {
        let script = MoshScript()
        let runtime = try await connected(script)
        let first = script.legs.bootstraps[0]
        let firstEngine = runtime.snapshot.live?.engine

        first.serverGone()
        try await eventually { script.all.count == 2 && runtime.phase == .connected }
        #expect(script.modes == [.initial, .automatic], "automatic: no prompts")
        #expect(script.legs.bootstraps.count == 2, "a new bootstrap; Zellij re-attaches")
        #expect(script.legs.resumes.isEmpty, "the dead session is not resumed")
        #expect(runtime.snapshot.live?.engine !== firstEngine)
        #expect(runtime.snapshot.notice == nil)
        #expect(await script.store.peek(script.key)?.port == script.legs.bootstraps[1].port)
    }

    @Test func aNewSessionAfterAGoneServerUsesTheBackoff() async throws {
        // The host is down for two attempts.
        let script = MoshScript()
        let runtime = try await connected(script)
        script.legs.failNextBootstraps([.ssh(.connectionRefused), .ssh(.connectionRefused)])
        script.legs.bootstraps[0].serverGone()
        try await eventually(timeout: .seconds(10)) { script.all.count == 4 && runtime.phase == .connected }
        #expect(script.modes == [.initial, .automatic, .automatic, .automatic])
    }

    @Test func aGoneServerEndsAPlainShell() async throws {
        let script = MoshScript(resumes: false)
        let runtime = try await connected(script)
        script.legs.bootstraps[0].serverGone()
        try await eventually { runtime.phase == .remoteEnded(.serverGone) }
        try await Task.sleep(for: .milliseconds(150))
        #expect(script.all.count == 1, "no automatic new shell")
        #expect(runtime.phase.chip(now: .now)?.text == "Session ended on the server")
        #expect(runtime.phase.retryLabel == "Reopen")
        #expect(runtime.phase.isSettled)
        #expect(runtime.snapshot.live != nil, "the last screen stays")

        runtime.userRetry()
        try await eventually { runtime.phase == .connected }
        #expect(script.modes == [.initial, .user])
    }

    @Test func theRemoteProgramEndingEndsTheSession() async throws {
        let script = MoshScript()
        let runtime = try await connected(script)
        script.legs.bootstraps[0].end(.remoteClosed(exitStatus: nil))
        try await eventually { runtime.phase == .remoteEnded(.programEnded) }
        try await Task.sleep(for: .milliseconds(150))
        #expect(script.all.count == 1, "not reconnected: over SSH a missing exit status would be")
        #expect(runtime.phase.cardMessage == "The remote program ended.")
    }

    // MARK: Resume after the process died

    @Test func aRestoredSessionResumesFromItsSnapshotIntoAFreshEngine() async throws {
        let script = MoshScript(resumes: false)
        // The previous process.
        let lease = await script.store.takeOver(script.key)
        await script.store.save(MoshSnapshotStoreTests.snapshot(port: 60777), for: lease)
        await script.store.release(lease, delete: false)

        let runtime = try await connected(script, restored: true)
        #expect(script.modes == [.automatic])
        #expect(script.legs.resumedFrom.map(\.port) == [60777])
        #expect(script.legs.bootstraps.isEmpty)
        #expect(runtime.snapshot.notice == nil, "the same shell: nothing to announce")
        #expect(runtime.snapshot.link != nil)
        // The repaint goes into the new engine.
        script.legs.resumes[0].emit("\u{1b}[H\u{1b}[2Jrepainted")
        let engine = try #require(runtime.snapshot.live?.engine)
        try await eventually {
            guard let state = try? engine.makeRenderState() else { return false }
            state.update(honoringRenderHold: false)
            return state.rows()[0].text.contains("repainted")
        }
    }

    @Test func aRestoredPlainShellWhoseServerIsGoneEnds() async throws {
        let legs = LegScript(resumeFailures: [.udpUnreachable(.portUnreachable)])
        let script = MoshScript(legs: legs, resumes: false)
        let lease = await script.store.takeOver(script.key)
        await script.store.save(MoshSnapshotStoreTests.snapshot(), for: lease)
        await script.store.release(lease, delete: false)

        let runtime = runtime(script, restored: true)
        runtime.start()
        try await eventually { runtime.phase == .remoteEnded(.serverGone) }
        #expect(script.legs.bootstraps.isEmpty)
    }

    // MARK: SSH fallback

    @Test func theFallbackIsReportedAndBehavesLikeSSH() async throws {
        let legs = LegScript(bootstrapFailures: [.udpUnreachable(.noResponse(afterSeconds: 8))])
        let script = MoshScript(legs: legs)
        let runtime = try await connected(script)
        let snapshot = runtime.snapshot
        #expect(snapshot.fallback?.notice == "Mosh unreachable (UDP blocked?) — using SSH")
        #expect(snapshot.link == nil, "not a roaming connection")
        let chip = runtime.phase.chip(fallbackNotice: snapshot.fallback?.notice, now: .now)
        #expect(chip?.text == "Mosh unreachable (UDP blocked?) — using SSH")
        #expect(chip?.tapRetriesMosh == true)

        // Back from the background: probed like SSH; dead → reconnect.
        let ssh = script.legs.fallbacks[0]
        ssh.setAnswersProbes(false)
        runtime.backgrounded()
        runtime.foregrounded()
        try await eventually { script.all.count == 2 && runtime.phase == .connected }
        #expect(ssh.probeCalls == 1)
        #expect(script.legs.bootstraps[0].rebinds == 0)
    }

    @Test func retryMoshReplacesTheFallbackConnection() async throws {
        let legs = LegScript(bootstrapFailures: [.udpUnreachable(.noResponse(afterSeconds: 8))])
        let script = MoshScript(legs: legs)
        let runtime = try await connected(script)
        #expect(runtime.snapshot.fallback != nil)

        // UDP works now.
        runtime.restart()
        try await eventually { script.all.count == 2 && runtime.phase == .connected }
        #expect(script.modes == [.initial, .user])
        #expect(runtime.snapshot.fallback == nil)
        #expect(runtime.snapshot.link != nil)
        try await eventually { script.legs.fallbacks[0].isClosed }
    }

    @Test func aSilentSessionCanBeReplacedByTheUser() async throws {
        let script = MoshScript()
        let runtime = try await connected(script)
        let first = script.legs.bootstraps[0]
        first.goSilent(for: .seconds(40))
        try await eventually { runtime.snapshot.link?.silentSince != nil }

        runtime.restart()
        try await eventually { script.all.count == 2 && runtime.phase == .connected }
        try await eventually { first.closeCalls == 1 }
        #expect(script.legs.resumes.isEmpty, "the session being closed is not resumed")
        #expect(runtime.snapshot.link?.silentSince == nil)
        // The old transport's cleanup did not take the new session's snapshot with it.
        try await Task.sleep(for: .milliseconds(50))
        #expect(await script.store.peek(script.key)?.port == script.legs.bootstraps[1].port)
    }

    @Test func closingEndsTheRemoteSessionAndForgetsTheSnapshot() async throws {
        let script = MoshScript()
        let runtime = try await connected(script)
        #expect(await script.store.hasSnapshot(script.key))
        runtime.close()
        try await eventually { script.legs.bootstraps[0].closeCalls == 1 }
        try await eventuallyAsync { await !script.store.hasSnapshot(script.key) }
    }
}
