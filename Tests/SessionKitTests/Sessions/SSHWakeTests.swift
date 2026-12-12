import Foundation
import Synchronization
import TerminalCore
import Testing
import Transport

@testable import SessionKit

/// Waking up an SSH session (ADR 0010, change of 2026-11-11): pause detection, the race
/// between the probe of the old connection and a new one signed in on speculation, the
/// grace before anything is shown, held input, the first frame before the swap, the
/// scheduler, and time spent suspended.
@Suite struct SSHWakeTests {
    // MARK: A scripted transport that can sign in without starting its session

    /// Like `FakeTransport`, plus `prepare()` (held until `finishPrepare`), probes that the
    /// test answers, and a record of whether the session (pty, startup command) was started.
    final class StagedTransport: TerminalTransport, LivenessProbing, PreparableTransport {
        struct Storage {
            var prepareCalls = 0
            var prepared = false
            var sessionStarted = false
            var connected = false
            var closed = false
            var written: [UInt8] = []
            var probes: [CheckedContinuation<Bool, Never>] = []
            var probeCalls = 0
        }

        let output: AsyncStream<Data>
        let state: AsyncStream<TransportState>
        private let outputContinuation: AsyncStream<Data>.Continuation
        private let stateContinuation: AsyncStream<TransportState>.Continuation
        private let gate: AsyncStream<Result<Void, TransportError>>
        private let gateContinuation: AsyncStream<Result<Void, TransportError>>.Continuation
        private let storage = Mutex(Storage())
        /// `prepare` waits for `finishPrepare`; otherwise it signs in at once.
        let holdPrepare: Bool
        /// Output sent right after the session started (the program's first screen).
        let firstScreen: String?

        init(holdPrepare: Bool = false, firstScreen: String? = "screen") {
            self.holdPrepare = holdPrepare
            self.firstScreen = firstScreen
            (output, outputContinuation) = AsyncStream.makeStream(of: Data.self)
            (state, stateContinuation) = AsyncStream.makeStream(of: TransportState.self)
            (gate, gateContinuation) = AsyncStream.makeStream(of: Result<Void, TransportError>.self)
        }

        var snapshot: Storage { storage.withLock { $0 } }

        func prepare() async throws {
            let first = storage.withLock { storage -> Bool in
                storage.prepareCalls += 1
                return storage.prepareCalls == 1
            }
            guard first else { return }
            stateContinuation.yield(.connecting)
            if holdPrepare {
                var outcome: Result<Void, TransportError> = .failure(.cancelled)
                for await result in gate {
                    outcome = result
                    break
                }
                if case .failure(let error) = outcome {
                    stateContinuation.yield(.failed(error))
                    stateContinuation.finish()
                    outputContinuation.finish()
                    throw error
                }
            }
            if storage.withLock({ $0.closed }) { throw TransportError.cancelled }
            stateContinuation.yield(.authenticating)
            storage.withLock { $0.prepared = true }
        }

        func finishPrepare(_ result: Result<Void, TransportError> = .success(())) {
            gateContinuation.yield(result)
        }

        func connect() async throws {
            try await prepare()
            storage.withLock {
                $0.sessionStarted = true
                $0.connected = true
            }
            stateContinuation.yield(.connected)
            if let firstScreen { outputContinuation.yield(Data(firstScreen.utf8)) }
        }

        func probeLiveness(timeout: Duration) async -> Bool {
            await withCheckedContinuation { continuation in
                storage.withLock {
                    $0.probeCalls += 1
                    $0.probes.append(continuation)
                }
            }
        }

        /// Answers the oldest open probe.
        func answerProbe(_ alive: Bool) {
            let continuation = storage.withLock { $0.probes.isEmpty ? nil : $0.probes.removeFirst() }
            continuation?.resume(returning: alive)
        }

        var openProbes: Int { storage.withLock { $0.probes.count } }

        func emit(_ text: String) {
            outputContinuation.yield(Data(text.utf8))
        }

        func drop() {
            storage.withLock { $0.connected = false }
            stateContinuation.yield(.disconnected(.connectionLost(detail: nil)))
            stateContinuation.finish()
            outputContinuation.finish()
        }

        func write(_ data: Data) async throws {
            guard storage.withLock({ $0.connected }) else { throw TransportError.notConnected }
            storage.withLock { $0.written += Array(data) }
        }

        func resize(cols: Int, rows: Int) async throws {}

        func close() async {
            let (first, wasConnected) = storage.withLock { storage -> (Bool, Bool) in
                if storage.closed { return (false, false) }
                storage.closed = true
                defer { storage.connected = false }
                return (true, storage.connected)
            }
            guard first else { return }
            gateContinuation.yield(.failure(.cancelled))
            for continuation in storage.withLock({ storage -> [CheckedContinuation<Bool, Never>] in
                defer { storage.probes = [] }
                return storage.probes
            }) {
                continuation.resume(returning: false)
            }
            stateContinuation.yield(wasConnected ? .disconnected(.closedByUser) : .failed(.cancelled))
            stateContinuation.finish()
            outputContinuation.finish()
        }
    }

    /// One transport per attempt, from a list of prepared ones (then fresh ones).
    final class Script: Sendable {
        struct Made: Sendable {
            let mode: ReconnectMachine.ConnectMode
            let transport: StagedTransport
            let engine: GhosttyTerminalEngine
        }

        private let queue: Mutex<[StagedTransport]>
        private let made = Mutex<[Made]>([])

        init(_ transports: [StagedTransport]) {
            queue = Mutex(transports)
        }

        var all: [Made] { made.withLock { $0 } }
        var count: Int { all.count }
        func transport(_ index: Int) -> StagedTransport { all[index].transport }

        var factory: SessionConnectionFactory {
            SessionConnectionFactory { [self] mode, size, callbacks in
                let transport = queue.withLock { $0.isEmpty ? StagedTransport() : $0.removeFirst() }
                guard let engine = try? GhosttyTerminalEngine(cols: size.cols, rows: size.rows) else {
                    return .failure(.invalidConfiguration(detail: "engine"))
                }
                made.withLock { $0.append(Made(mode: mode, transport: transport, engine: engine)) }
                return .success(
                    SessionConnection(
                        engine: engine,
                        pump: TerminalSessionPump(
                            engine: engine, transport: transport, initialSize: size, callbacks: callbacks)))
            }
        }
    }

    /// The runtime's clock: real time plus jumps (time suspended).
    final class Clock: Sendable {
        private let offset = Mutex(Duration.zero)
        func now() -> ContinuousClock.Instant { ContinuousClock.now + offset.withLock { $0 } }
        func jump(_ duration: Duration) { offset.withLock { $0 += duration } }
    }

    static let quick = ReconnectPolicy(
        delays: [.zero, .milliseconds(30), .milliseconds(60)], maxAttempts: 4, stableAfter: .zero,
        probeTimeout: .seconds(3))

    static func screen(_ engine: GhosttyTerminalEngine?) -> String {
        guard let engine, let state = try? engine.makeRenderState() else { return "" }
        state.update(honoringRenderHold: false)
        return state.rows().map(\.text).joined(separator: "\n")
    }

    /// A runtime whose first connection is up and shows its screen.
    static func connected(
        _ script: Script, resumes: Bool = true, policy: ReconnectPolicy = quick, clock: Clock = Clock(),
        scheduler: ReconnectScheduler? = nil, inputGrace: Duration = SessionWake.grace,
        inputMaxAge: Duration = SessionRuntime.heldInputMaxAge
    ) async throws -> SessionRuntime {
        let runtime = SessionRuntime(
            policy: policy, resumesRemoteSession: resumes, factory: script.factory, scheduler: scheduler,
            inputGrace: inputGrace, inputMaxAge: inputMaxAge,
            now: { clock.now() })
        runtime.start()
        try await eventually { runtime.phase == .connected && runtime.snapshot.liveIsCurrent }
        return runtime
    }

    // MARK: Pause detection (ReconnectMachine, SuspensionDetector)

    func t(_ seconds: Double) -> ContinuousClock.Instant {
        Self.origin + .milliseconds(Int(seconds * 1000))
    }
    static let origin = ContinuousClock.now

    func connectedMachine(_ policy: ReconnectPolicy = ReconnectPolicy()) -> ReconnectMachine {
        var machine = ReconnectMachine(policy: policy, resumesRemoteSession: true)
        _ = machine.start(now: t(0))
        _ = machine.transportChanged(.connected, now: t(0))
        return machine
    }

    @Test func aLongPauseRacesANewConnectionAtOnce() {
        var machine = connectedMachine()
        _ = machine.backgrounded()
        #expect(
            machine.foregrounded(now: t(100), pausedFor: .seconds(30))
                == [.probe(timeout: .seconds(3)), .preconnect(after: .zero)])
        #expect(machine.phase == .connected)
    }

    @Test func aShortPauseProbesFirstAndConnectsOnlyIfTheProbeIsSlow() {
        var machine = connectedMachine()
        _ = machine.backgrounded()
        #expect(
            machine.foregrounded(now: t(100), pausedFor: .seconds(5))
                == [.probe(timeout: .seconds(3)), .preconnect(after: .milliseconds(500))])
    }

    @Test func theThresholdIsATunable() {
        var policy = ReconnectPolicy(raceAfterPause: .seconds(60))
        var machine = connectedMachine(policy)
        _ = machine.backgrounded()
        #expect(machine.foregrounded(now: t(100), pausedFor: .seconds(30)).last == .preconnect(after: .milliseconds(500)))
        policy.raceAfterPause = nil
        machine = connectedMachine(policy)
        _ = machine.backgrounded()
        #expect(machine.foregrounded(now: t(100), pausedFor: .seconds(600)) == [.probe(timeout: .seconds(3))])
        #expect(ReconnectPolicy.probeThenReconnect.raceAfterPause == nil)
    }

    @Test func timeSuspendedDoesNotCountAsAStableConnection() {
        // A streak: lost at once after connecting, twice.
        var machine = ReconnectMachine(
            policy: ReconnectPolicy(delays: [.zero, .seconds(5)], stableAfter: .seconds(10)),
            resumesRemoteSession: true, restored: true)
        _ = machine.start(now: t(0))
        _ = machine.transportChanged(.connected, now: t(1))
        _ = machine.backgrounded()
        // Away ten minutes, one second of it running.
        _ = machine.foregrounded(now: t(602), pausedFor: .seconds(600))
        // Lost a second after the return: two seconds connected, not 601.
        #expect(
            machine.probeFinished(alive: false, now: t(603))
                == [.closeTransport, .schedule(.seconds(5))])
        #expect(machine.phase == .waiting(nextAttempt: 2, until: t(608)))
    }

    @Test func suspensionDetectorMeasuresTheGap() {
        var detector = SuspensionDetector()
        #expect(detector.wake(at: t(5)) == .zero, "nothing marked: no known pause")
        detector.ran(at: t(10))
        detector.ran(at: t(11))
        #expect(detector.wake(at: t(95)) == .seconds(84))
        #expect(detector.lastRan == t(95))
        #expect(detector.wake(at: t(95.5)) == .milliseconds(500))
    }

    // MARK: Grace (chip and dimming)

    @Test func nothingIsShownWithinTheGrace() {
        let since = t(10)
        let early = since + .milliseconds(300)
        let late = since + SessionWake.grace
        #expect(SessionPhase.connected.chip(wakingSince: since, now: early) == nil)
        #expect(!SessionPhase.connected.looksDisconnected(wakingSince: since, now: early))
        #expect(SessionPhase.reconnecting(attempt: 1).chip(wakingSince: since, now: early) == nil)
        #expect(!SessionPhase.reconnecting(attempt: 1).looksDisconnected(wakingSince: since, now: early))

        // After it: "Reconnecting…" also while the old connection still counts as connected.
        #expect(SessionPhase.connected.chip(wakingSince: since, now: late)?.text == "Reconnecting…")
        #expect(SessionPhase.connected.looksDisconnected(wakingSince: since, now: late))
        #expect(SessionPhase.reconnecting(attempt: 1).chip(wakingSince: since, now: late)?.text == "Reconnecting…")

        // Without a wake-up: as before.
        #expect(SessionPhase.connected.chip(now: late) == nil)
        #expect(!SessionPhase.connected.looksDisconnected(wakingSince: nil, now: late))
        #expect(SessionPhase.reconnecting(attempt: 1).chip(now: early)?.text == "Reconnecting…")
        // Problems are shown at once, grace or not.
        let waiting = SessionPhase.waiting(nextAttempt: 2, until: since + .seconds(1))
        #expect(waiting.chip(wakingSince: since, now: early) != nil)
        #expect(waiting.looksDisconnected(wakingSince: since, now: early))
        #expect(SessionPhase.needsUser(.authentication).chip(wakingSince: since, now: early) != nil)
    }

    // MARK: The race (SessionRuntime)

    @Test func theOldConnectionAnswersFirstAndTheNewOneLeavesNothingBehind() async throws {
        let old = StagedTransport()
        let new = StagedTransport(holdPrepare: true)
        let script = Script([old, new])
        let changes = Recorder<SessionRuntime.Snapshot>()
        let runtime = try await Self.connected(script)
        let engine = runtime.snapshot.live?.engine

        runtime.backgrounded()
        runtime.foregrounded(pausedFor: .seconds(60))
        // The probe is out and a new connection is being signed in on speculation.
        try await eventually { old.openProbes == 1 && script.count == 2 && new.snapshot.prepareCalls == 1 }
        #expect(script.all[1].mode == .automatic)
        #expect(runtime.snapshot.wakingSince != nil)
        changes.append(runtime.snapshot)

        // Typed meanwhile: held, then written to the old connection when it answers.
        runtime.snapshot.live?.pump.sendInput(Array("ab".utf8))
        try await Task.sleep(for: .milliseconds(20))
        #expect(old.snapshot.written.isEmpty)

        old.answerProbe(true)
        try await eventually { new.snapshot.closed }
        #expect(!new.snapshot.sessionStarted, "never a pty or a startup command")
        #expect(runtime.phase == .connected)
        #expect(runtime.snapshot.live?.engine === engine, "no swap")
        #expect(runtime.snapshot.wakingSince == nil)
        try await eventually { old.snapshot.written == Array("ab".utf8) }
        #expect(script.count == 2)
        runtime.close()
    }

    @Test func theNewConnectionIsReadyFirstAndTakesOver() async throws {
        let old = StagedTransport()
        let new = StagedTransport(holdPrepare: true, firstScreen: "new-screen")
        let script = Script([old, new])
        let runtime = try await Self.connected(script)
        let oldEngine = runtime.snapshot.live?.engine
        old.emit("old-screen")
        try await eventually { Self.screen(oldEngine).contains("old-screen") }

        runtime.backgrounded()
        runtime.foregrounded(pausedFor: .seconds(60))
        try await eventually { new.snapshot.prepareCalls == 1 }
        #expect(!new.snapshot.sessionStarted)
        // Signed in while the probe still has no answer: the old connection is given up.
        new.finishPrepare()
        try await eventually { new.snapshot.sessionStarted }
        // The phase follows the session start on the runtime's own task.
        try await eventually { runtime.phase == .connected }
        try await eventually { runtime.snapshot.liveIsCurrent }
        #expect(runtime.snapshot.live?.engine !== oldEngine)
        let newScreen = Self.screen(runtime.snapshot.live?.engine)
        #expect(newScreen.contains("new-screen"))
        #expect(runtime.snapshot.wakingSince == nil)
        try await eventually { old.snapshot.closed }
        // The late answer of the old connection changes nothing.
        old.answerProbe(true)
        try await Task.sleep(for: .milliseconds(30))
        #expect(runtime.snapshot.live?.engine === script.all[1].engine)
        #expect(script.count == 2, "no third connection")
        runtime.close()
    }

    @Test func aFailedProbeTakesOverTheConnectionBeingSignedIn() async throws {
        let old = StagedTransport()
        let new = StagedTransport(holdPrepare: true)
        let script = Script([old, new])
        let runtime = try await Self.connected(script)

        runtime.backgrounded()
        runtime.foregrounded(pausedFor: .seconds(60))
        try await eventually { new.snapshot.prepareCalls == 1 && old.openProbes == 1 }
        old.answerProbe(false)
        try await eventually { runtime.phase == .reconnecting(attempt: 1) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(script.count == 2, "the speculative connection is the attempt")
        #expect(!new.snapshot.sessionStarted)
        new.finishPrepare()
        try await eventually { runtime.phase == .connected && runtime.snapshot.liveIsCurrent }
        #expect(new.snapshot.sessionStarted)
        #expect(runtime.snapshot.live?.engine === script.all[1].engine)
        runtime.close()
    }

    @Test func bothFailingFallsBackToTheBackoff() async throws {
        let old = StagedTransport()
        let new = StagedTransport(holdPrepare: true)
        let script = Script([old, new])
        let runtime = try await Self.connected(script)

        runtime.backgrounded()
        runtime.foregrounded(pausedFor: .seconds(60))
        try await eventually { new.snapshot.prepareCalls == 1 && old.openProbes == 1 }
        old.answerProbe(false)
        try await eventually { runtime.phase == .reconnecting(attempt: 1) }
        new.finishPrepare(.failure(.connectionRefused))
        // Attempt 1 failed: attempt 2 after the backoff, with a fresh connection.
        try await eventually { script.count == 3 }
        #expect(script.all[2].mode == .automatic)
        try await eventually { runtime.phase == .connected && runtime.snapshot.liveIsCurrent }
        #expect(runtime.snapshot.live?.engine === script.all[2].engine)
        runtime.close()
    }

    @Test func theNewOneFailingFirstLeavesItToTheProbe() async throws {
        let old = StagedTransport()
        let new = StagedTransport(holdPrepare: true)
        let script = Script([old, new, StagedTransport(holdPrepare: true)])
        let runtime = try await Self.connected(script)

        runtime.backgrounded()
        runtime.foregrounded(pausedFor: .seconds(60))
        try await eventually { new.snapshot.prepareCalls == 1 && old.openProbes == 1 }
        new.finishPrepare(.failure(.connectionRefused))
        try await Task.sleep(for: .milliseconds(30))
        #expect(runtime.phase == .connected, "nothing decided yet")
        // Alive after all.
        old.answerProbe(true)
        try await Task.sleep(for: .milliseconds(30))
        #expect(runtime.phase == .connected)
        #expect(script.count == 2)
        #expect(runtime.snapshot.wakingSince == nil)

        // The same with a dead one: an ordinary attempt 1, at once.
        runtime.backgrounded()
        runtime.foregrounded(pausedFor: .seconds(60))
        try await eventually { script.count == 3 && old.openProbes == 1 }
        script.transport(2).finishPrepare(.failure(.connectionRefused))
        try await Task.sleep(for: .milliseconds(30))
        old.answerProbe(false)
        try await eventually { script.count == 4 }
        try await eventually { runtime.phase == .connected && runtime.snapshot.liveIsCurrent }
        #expect(runtime.snapshot.live?.engine === script.all[3].engine)
        runtime.close()
    }

    @Test func aShortPauseWithALiveConnectionBuildsNothing() async throws {
        let old = StagedTransport()
        let script = Script([old])
        let runtime = try await Self.connected(
            script, policy: ReconnectPolicy(probeTimeout: .seconds(3), preconnectDelay: .milliseconds(300)))
        runtime.backgrounded()
        runtime.foregrounded(pausedFor: .seconds(5))
        try await eventually { old.openProbes == 1 }
        try await Task.sleep(for: .milliseconds(50))
        old.answerProbe(true)
        try await Task.sleep(for: .milliseconds(400))
        #expect(script.count == 1, "answered before the preconnect delay")
        #expect(runtime.snapshot.wakingSince == nil)
        runtime.close()
    }

    @Test func aShortPauseWithASlowProbeStartsTheNewConnectionAfterTheDelay() async throws {
        let old = StagedTransport()
        let script = Script([old])
        let runtime = try await Self.connected(
            script, policy: ReconnectPolicy(probeTimeout: .seconds(3), preconnectDelay: .milliseconds(100)))
        runtime.backgrounded()
        runtime.foregrounded(pausedFor: .seconds(5))
        try await Task.sleep(for: .milliseconds(50))
        #expect(script.count == 1)
        try await eventually { script.count == 2 }
        // Signed in at once (not held): it wins.
        let newEngine = script.all[1].engine
        try await eventually {
            runtime.phase == .connected && runtime.snapshot.liveIsCurrent && runtime.snapshot.live?.engine === newEngine
        }
        runtime.close()
    }

    @Test func aTransportThatCannotSignInAloneIsNeverStarted() async throws {
        // `FakeTransport` cannot sign in without starting its session: a speculative one is
        // built at most, and closed unstarted.
        let fakes = Recorder<FakeTransport>()
        let factory = SessionConnectionFactory { _, size, callbacks in
            let fake = FakeTransport()
            fakes.append(fake)
            let engine = try! GhosttyTerminalEngine(cols: size.cols, rows: size.rows)
            return .success(
                SessionConnection(
                    engine: engine,
                    pump: TerminalSessionPump(engine: engine, transport: fake, initialSize: size, callbacks: callbacks)))
        }
        let runtime = SessionRuntime(policy: Self.quick, resumesRemoteSession: true, factory: factory)
        runtime.start()
        try await eventually { runtime.phase == .connected }
        runtime.backgrounded()
        runtime.foregrounded(pausedFor: .seconds(60))
        try await eventually { fakes.values[0].probeCalls == 1 }
        try await eventually { runtime.snapshot.wakingSince == nil }
        try await Task.sleep(for: .milliseconds(50))
        #expect(runtime.phase == .connected)
        #expect(fakes.values.dropFirst().allSatisfy { $0.connectCalls == 0 })
        #expect(runtime.snapshot.live?.pump.connectionState == .connected)
        runtime.close()
    }

    @Test func aProbeThatRanAcrossASuspensionIsIgnored() async throws {
        let old = StagedTransport()
        let script = Script([old])
        let runtime = try await Self.connected(script, policy: ReconnectPolicy(raceAfterPause: nil))
        // A network change starts a probe; the app is suspended before it answers.
        runtime.networkChanged(satisfied: true)
        try await eventually { old.openProbes == 1 }
        runtime.backgrounded()
        runtime.foregrounded(pausedFor: .seconds(120))
        try await eventually { old.openProbes == 2 }
        // The first probe's deadline "expired" during the suspension: not a verdict.
        old.answerProbe(false)
        try await Task.sleep(for: .milliseconds(30))
        #expect(runtime.phase == .connected)
        old.answerProbe(true)
        try await eventually { runtime.snapshot.wakingSince == nil }
        #expect(runtime.phase == .connected)
        #expect(script.count == 1)
        runtime.close()
    }

    @Test func theBackoffAfterASuspensionDoesNotWaitForAnOldDeadline() async throws {
        let clock = Clock()
        let old = StagedTransport()
        let script = Script([old, StagedTransport(holdPrepare: true)])
        let runtime = try await Self.connected(
            script, policy: ReconnectPolicy(delays: [.seconds(60)], stableAfter: .zero), clock: clock)
        old.drop()
        try await eventually {
            if case .waiting = runtime.phase { return true }
            return false
        }
        runtime.backgrounded()
        clock.jump(.seconds(30))
        runtime.foregrounded(pausedFor: .seconds(30))
        try await eventually { script.count == 2 }
        #expect(runtime.phase == .reconnecting(attempt: 1))
        runtime.close()
    }

    @Test func anAttemptUnderWayDuringALongPauseStartsOver() async throws {
        let old = StagedTransport()
        // Attempt 1 hangs in its handshake (the suspension killed it).
        let stuck = StagedTransport(holdPrepare: true)
        let script = Script([old, stuck])
        let runtime = try await Self.connected(script)
        old.drop()
        try await eventually { stuck.snapshot.prepareCalls == 1 }
        runtime.backgrounded()
        runtime.foregrounded(pausedFor: .seconds(5))
        try await Task.sleep(for: .milliseconds(30))
        #expect(script.count == 2, "a short pause leaves the attempt alone")
        runtime.backgrounded()
        runtime.foregrounded(pausedFor: .seconds(60))
        try await eventually { script.count == 3 }
        #expect(script.all[2].mode == .automatic)
        try await eventually { stuck.snapshot.closed }
        try await eventually { runtime.phase == .connected && runtime.snapshot.liveIsCurrent }
        #expect(runtime.snapshot.live?.engine === script.all[2].engine)
        runtime.close()

        var machine = ReconnectMachine(resumesRemoteSession: true)
        #expect(machine.restartStuckAttempt(now: t(0)).isEmpty, "only while reconnecting")
    }

    @Test func goingToTheBackgroundDropsASpeculativeConnection() async throws {
        let old = StagedTransport()
        let new = StagedTransport(holdPrepare: true)
        let script = Script([old, new, StagedTransport(holdPrepare: true)])
        let runtime = try await Self.connected(script)
        runtime.networkChanged(satisfied: true)
        try await eventually { new.snapshot.prepareCalls == 1 }
        runtime.backgrounded()
        try await eventually { new.snapshot.closed }
        #expect(!new.snapshot.sessionStarted)
        // Back: a fresh one is prepared.
        runtime.foregrounded(pausedFor: .seconds(60))
        try await eventually { script.count == 3 }
        old.answerProbe(true)
        old.answerProbe(true)
        try await eventually { script.transport(2).snapshot.closed }
        #expect(runtime.phase == .connected)
        runtime.close()
    }

    @Test func aSpeculativeConnectionDoesNotOutliveTheConnectedPhase() async throws {
        let old = StagedTransport()
        let new = StagedTransport(holdPrepare: true)
        // A streak, so that the loss waits for the backoff instead of reconnecting at once.
        let runtime = try await Self.connected(
            Script([old, new]), policy: ReconnectPolicy(delays: [.seconds(30)], stableAfter: .seconds(60)))
        runtime.networkChanged(satisfied: true)
        try await eventually { new.snapshot.prepareCalls == 1 }
        old.drop()
        try await eventually {
            if case .waiting = runtime.phase { return true }
            return false
        }
        try await eventually { new.snapshot.closed }
        #expect(!new.snapshot.sessionStarted)
        runtime.close()
    }

    // MARK: First frame before the swap

    @Test func theOldScreenStaysUntilTheNewProgramPaintedItsFirst() async throws {
        let old = StagedTransport()
        let new = StagedTransport(firstScreen: nil)
        let script = Script([old, new])
        let runtime = try await Self.connected(script)
        let oldEngine = runtime.snapshot.live?.engine
        old.drop()
        try await eventually { new.snapshot.sessionStarted }
        try await eventually { runtime.phase == .connected }
        try await Task.sleep(for: .milliseconds(100))
        // Connected, but nothing painted yet: the old picture stays.
        #expect(runtime.snapshot.live?.engine === oldEngine)
        #expect(!runtime.snapshot.liveIsCurrent)
        new.emit("first frame")
        try await eventually { runtime.snapshot.liveIsCurrent }
        let firstScreen = Self.screen(runtime.snapshot.live?.engine)
        #expect(firstScreen.contains("first frame"))
        runtime.close()
    }

    @Test func theSwapHappensAfterTheLimitWithoutOutput() async throws {
        let old = StagedTransport()
        let new = StagedTransport(firstScreen: nil)
        let runtime = try await Self.connected(Script([old, new]))
        old.drop()
        try await eventually { runtime.phase == .connected && new.snapshot.sessionStarted }
        let start = ContinuousClock.now
        try await eventually(timeout: .seconds(3)) { runtime.snapshot.liveIsCurrent }
        #expect(ContinuousClock.now - start >= SessionRuntime.firstFrameLimit - .milliseconds(100))
        runtime.close()
    }

    // MARK: Keys typed during a wake-up

    /// Wakes a session whose connection is dead, types `typed` after `typeAfter`, lets the
    /// new connection connect after `connectAfter`; returns what the new connection got.
    ///
    /// - Parameter awaiting: how many bytes the new connection is expected to get. They are
    ///   written by the pump's own task, so the test waits for them; a fixed pause is only
    ///   right where nothing is expected.
    func replay(
        resumes: Bool, typed: [UInt8], typeAfter: Duration = .zero,
        connectAfter: Duration = .milliseconds(100), grace: Duration = .seconds(60), awaiting: Int = 0
    ) async throws -> [UInt8] {
        let old = StagedTransport()
        let new = StagedTransport(holdPrepare: true)
        let script = Script([old, new])
        // Both limits are measured in real time and are far wider here than in the app. On a
        // two-core machine, with the whole suite starting at once, this test has taken over
        // three seconds from the wake-up to the hand-over: longer than the grace it types
        // in and than the age its keys may have (2 s, `replayRules` tests that limit).
        let runtime = try await Self.connected(
            script, resumes: resumes, inputGrace: grace, inputMaxAge: .seconds(120))
        let pump = try #require(runtime.snapshot.live?.pump)
        runtime.backgrounded()
        runtime.foregrounded(pausedFor: .seconds(60))
        // `typeAfter` counts from the start of the hold (the wake-up).
        try await eventually { pump.isHoldingInput }
        if typeAfter > .zero { try await Task.sleep(for: typeAfter) }
        pump.sendInput(typed)
        try await eventually { new.snapshot.prepareCalls == 1 }
        try await Task.sleep(for: connectAfter)
        new.finishPrepare()
        try await eventually { runtime.snapshot.liveIsCurrent && runtime.phase == .connected }
        if awaiting > 0 {
            try await eventually { new.snapshot.written.count >= awaiting }
        } else {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(old.snapshot.written.isEmpty, "nothing went into the dead connection")
        runtime.close()
        return new.snapshot.written
    }

    @Test func keysTypedWithinTheGraceGoToTheReplacement() async throws {
        #expect(try await replay(resumes: true, typed: Array("ls".utf8), awaiting: 2) == Array("ls".utf8))
    }

    @Test func aFreshPlainShellNeverGetsThem() async throws {
        #expect(try await replay(resumes: false, typed: Array("ls".utf8)).isEmpty)
    }

    @Test func keysTypedAfterTheGraceAreDropped() async throws {
        #expect(try await replay(resumes: true, typed: Array("ls".utf8), typeAfter: .milliseconds(500), grace: .milliseconds(200)).isEmpty)
    }

    @Test func tooMuchIsDroppedAsAWhole() async throws {
        let long = [UInt8](repeating: UInt8(ascii: "x"), count: SessionRuntime.heldInputMaxBytes + 1)
        #expect(try await replay(resumes: true, typed: long).isEmpty)
    }

    @Test func replayRules() {
        let now = ContinuousClock.now
        func held(_ bytes: String, age: Duration, incomplete: Bool = false) -> TerminalSessionPump.HeldInput {
            TerminalSessionPump.HeldInput(
                bytes: Array(bytes.utf8), firstTypedAt: now - age, lateBytes: 0, isIncomplete: incomplete)
        }
        #expect(SessionRuntime.mayReplay(held("ls", age: .seconds(1)), resumesRemoteSession: true, now: now))
        #expect(!SessionRuntime.mayReplay(held("ls", age: .seconds(1)), resumesRemoteSession: false, now: now))
        #expect(!SessionRuntime.mayReplay(held("ls", age: .milliseconds(2100)), resumesRemoteSession: true, now: now))
        #expect(!SessionRuntime.mayReplay(held("ls", age: .zero, incomplete: true), resumesRemoteSession: true, now: now))
        #expect(!SessionRuntime.mayReplay(held("", age: .zero), resumesRemoteSession: true, now: now))
        let max = String(repeating: "y", count: SessionRuntime.heldInputMaxBytes)
        #expect(SessionRuntime.mayReplay(held(max, age: .zero), resumesRemoteSession: true, now: now))
        #expect(!SessionRuntime.mayReplay(held(max + "y", age: .zero), resumesRemoteSession: true, now: now))
    }

    @Test func thePumpHoldsAndReleasesInOrder() async throws {
        let harness = try Harness()
        try await harness.connect()
        harness.pump.sendInput(Array("a".utf8))
        try await eventually { harness.transport.written == Array("a".utf8) }
        harness.pump.holdInput(acceptingFor: .milliseconds(100))
        harness.pump.sendInput(Array("b".utf8))
        harness.pump.perform([.send(Array("c".utf8))])
        try await Task.sleep(for: .milliseconds(150))
        harness.pump.sendInput(Array("d".utf8))
        #expect(harness.transport.written == Array("a".utf8))
        harness.pump.releaseHeldInput()
        try await eventually { harness.transport.written == Array("abcd".utf8) }
        #expect(!harness.pump.isHoldingInput)
    }

    @Test func takenInputSeparatesTheGraceFromLaterKeys() async throws {
        let harness = try Harness()
        try await harness.connect()
        harness.pump.holdInput(acceptingFor: .milliseconds(100))
        harness.pump.sendInput(Array("ab".utf8))
        try await Task.sleep(for: .milliseconds(150))
        harness.pump.sendInput(Array("cde".utf8))
        let held = try #require(harness.pump.takeHeldInput())
        #expect(held.bytes == Array("ab".utf8))
        #expect(held.lateBytes == 3)
        #expect(!held.isIncomplete)
        #expect(held.firstTypedAt != nil)
        #expect(harness.pump.takeHeldInput() == nil)
        try await Task.sleep(for: .milliseconds(20))
        #expect(harness.transport.written.isEmpty)

        // A timed pause (key bar macro) cannot be replayed faithfully.
        harness.pump.holdInput(acceptingFor: .seconds(1))
        harness.pump.perform([.send([0x01]), .delay(.milliseconds(10)), .send([0x02])])
        #expect(harness.pump.takeHeldInput()?.isIncomplete == true)
    }

    // MARK: Several sessions (ReconnectScheduler)

    @Test func theSchedulerBoundsAndPutsTheSessionOnScreenFirst() async throws {
        let scheduler = ReconnectScheduler(limit: 2, headStart: .seconds(10))
        scheduler.beginWake()
        let admitted = Recorder<String>()
        let others = Task {
            await withTaskGroup(of: Void.self) { group in
                for name in ["b", "c", "d"] {
                    group.addTask {
                        if await scheduler.acquire(priority: false) { admitted.append(name) }
                    }
                }
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(admitted.values.isEmpty, "the others wait for the session on screen")
        #expect(await scheduler.acquire(priority: true))
        admitted.append("a")
        #expect(admitted.values == ["a"])
        // Done with its wake-up: the others go, two at a time in all.
        scheduler.priorityResolved()
        try await eventually { admitted.values.count == 2 }
        try await Task.sleep(for: .milliseconds(30))
        #expect(admitted.values.count == 2, "limit 2: a and one other")
        scheduler.release()
        try await eventually { admitted.values.count == 3 }
        scheduler.release()
        try await eventually { admitted.values.count == 4 }
        await others.value
        #expect(scheduler.running == 2)
    }

    @Test func theHeadStartEndsByItself() async throws {
        let scheduler = ReconnectScheduler(limit: 4, headStart: .milliseconds(100))
        scheduler.beginWake()
        let start = ContinuousClock.now
        #expect(await scheduler.acquire(priority: false))
        #expect(ContinuousClock.now - start >= .milliseconds(90))
        // Outside a wake-up nobody waits.
        let again = ContinuousClock.now
        #expect(await scheduler.acquire(priority: false))
        #expect(ContinuousClock.now - again < .milliseconds(50))
    }

    @Test func aCancelledWaiterTakesNoSlot() async throws {
        let scheduler = ReconnectScheduler(limit: 1, headStart: .zero)
        #expect(await scheduler.acquire(priority: false))
        let waiter = Task { await scheduler.acquire(priority: false) }
        try await eventually { scheduler.waiting == 1 }
        waiter.cancel()
        #expect(await waiter.value == false)
        #expect(scheduler.waiting == 0)
        scheduler.release()
        #expect(scheduler.running == 0)
    }

    @Test func deadSessionsReconnectTogetherWithTheActiveOneFirst() async throws {
        let scheduler = ReconnectScheduler(limit: 4, headStart: .seconds(10))
        let olds = (0..<3).map { _ in StagedTransport() }
        let news = (0..<3).map { _ in StagedTransport(holdPrepare: true) }
        let scripts = (0..<3).map { Script([olds[$0], news[$0]]) }
        var started: [SessionRuntime] = []
        for script in scripts { started.append(try await Self.connected(script, scheduler: scheduler)) }
        let runtimes = started

        for runtime in runtimes { runtime.backgrounded() }
        scheduler.beginWake()
        for (index, runtime) in runtimes.enumerated() {
            runtime.foregrounded(pausedFor: .seconds(60), priority: index == 0)
        }
        // The active session builds its new connection; the others wait for it.
        try await eventually { news[0].snapshot.prepareCalls == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(news[1].snapshot.prepareCalls == 0 && news[2].snapshot.prepareCalls == 0)
        // It is up and shows its first screen: the others start, together.
        news[0].finishPrepare()
        try await eventually { runtimes[0].snapshot.liveIsCurrent && runtimes[0].phase == .connected }
        try await eventually { news[1].snapshot.prepareCalls == 1 && news[2].snapshot.prepareCalls == 1 }
        #expect(scheduler.running == 2)
        news[1].finishPrepare()
        news[2].finishPrepare()
        for runtime in runtimes {
            try await eventually { runtime.phase == .connected && runtime.snapshot.liveIsCurrent }
        }
        try await eventually { scheduler.running == 0 }
        for runtime in runtimes { runtime.close() }
    }

    @Test func anActiveSessionThatIsAliveDoesNotHoldTheOthersBack() async throws {
        let scheduler = ReconnectScheduler(limit: 4, headStart: .seconds(10))
        let activeOld = StagedTransport()
        let other = Script([StagedTransport(), StagedTransport(holdPrepare: true)])
        let active = try await Self.connected(Script([activeOld, StagedTransport(holdPrepare: true)]), scheduler: scheduler)
        let background = try await Self.connected(other, scheduler: scheduler)
        active.backgrounded()
        background.backgrounded()
        scheduler.beginWake()
        active.foregrounded(pausedFor: .seconds(60), priority: true)
        background.foregrounded(pausedFor: .seconds(60))
        try await eventually { activeOld.openProbes == 1 }
        activeOld.answerProbe(true)
        try await eventually { other.count == 2 && other.transport(1).snapshot.prepareCalls == 1 }
        active.close()
        background.close()
    }

    // MARK: Network path (no waiting for the monitor; time suspended)

    @Test func theFirstAttemptDoesNotWaitForThePathMonitor() async throws {
        let script = Script([StagedTransport()])
        let runtime = SessionRuntime(resumesRemoteSession: true, factory: script.factory)
        runtime.start()
        try await eventually { runtime.phase == .connected }
        runtime.close()
    }

    @Test func comingBackOnlineIsActedOnAtOnce() {
        let wifi = NetworkPathSnapshot(isSatisfied: true, interface: .wifi, signature: "en0")
        var tracker = NetworkPathTracker()
        _ = tracker.update(wifi, now: t(0))
        _ = tracker.settle(now: t(0))
        #expect(tracker.update(.offline, now: t(1)) == .milliseconds(700))
        #expect(tracker.settle(now: t(1.7)) == .offline)
        #expect(tracker.update(wifi, now: t(5)) == .zero)
        #expect(tracker.settle(now: t(5)) == .online)
    }

    @Test func aPathPendingAcrossASuspensionSettlesAgainAfterTheReturn() {
        let wifi = NetworkPathSnapshot(isSatisfied: true, interface: .wifi, signature: "en0")
        let cellular = NetworkPathSnapshot(isSatisfied: true, interface: .cellular, signature: "pdp_ip0")
        var tracker = NetworkPathTracker()
        _ = tracker.update(wifi, now: t(0))
        _ = tracker.settle(now: t(0))
        // Pending when the app was suspended; ten minutes later it has not "held" 0.7 s.
        #expect(tracker.update(cellular, now: t(1)) == .milliseconds(700))
        #expect(tracker.wake(now: t(601)) == .milliseconds(700))
        #expect(tracker.settle(now: t(601)) == nil)
        #expect(tracker.settle(now: t(601.7)) == .online)
        #expect(tracker.wake(now: t(700)) == nil, "nothing pending")

        // Pending "back online" is taken at once after the return.
        _ = tracker.update(.offline, now: t(800))
        _ = tracker.settle(now: t(801))
        #expect(tracker.update(wifi, now: t(802)) == .zero)
        #expect(tracker.wake(now: t(900)) == .zero)
        #expect(tracker.settle(now: t(900)) == .online)
    }
}
