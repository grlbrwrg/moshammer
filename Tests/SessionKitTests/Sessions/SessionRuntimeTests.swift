import Foundation
import Synchronization
import TerminalCore
import Testing
import Transport

@testable import SessionKit

/// `SessionRuntime` with scripted transports: the machine's effects really happen.
@Suite struct SessionRuntimeTests {
    /// Hands out one scripted transport per attempt and remembers them.
    final class Script: Sendable {
        struct Attempt: Sendable {
            let mode: ReconnectMachine.ConnectMode
            let transport: FakeTransport
            let engine: GhosttyTerminalEngine
        }

        private let attempts = Mutex<[Attempt]>([])
        private let failures: Mutex<[TransportError?]>
        let titles = Recorder<String>()
        let clipboard = Recorder<String>()
        let changes = Recorder<Bool>()

        /// - Parameter failures: per attempt, the error its transport fails with (`nil` =
        ///   connects). Attempts beyond the list connect.
        init(failures: [TransportError?] = []) {
            self.failures = Mutex(failures)
        }

        var all: [Attempt] { attempts.withLock { $0 } }
        var modes: [ReconnectMachine.ConnectMode] { all.map(\.mode) }

        var factory: SessionConnectionFactory {
            SessionConnectionFactory { [self] mode, size, callbacks in
                let failure = failures.withLock { $0.isEmpty ? nil : $0.removeFirst() }
                let transport = FakeTransport(failure: failure)
                guard let engine = try? GhosttyTerminalEngine(cols: size.cols, rows: size.rows) else {
                    return .failure(.invalidConfiguration(detail: "engine"))
                }
                attempts.withLock { $0.append(Attempt(mode: mode, transport: transport, engine: engine)) }
                return .success(
                    SessionConnection(
                        engine: engine,
                        pump: TerminalSessionPump(
                            engine: engine, transport: transport, initialSize: size, callbacks: callbacks)))
            }
        }

        var events: SessionRuntime.Events {
            SessionRuntime.Events(
                onChange: { [changes] in changes.append(true) },
                onTitle: { [titles] in titles.append($0) },
                onClipboardWrite: { [clipboard] in clipboard.append($0.text ?? "") })
        }
    }

    private let quick = ReconnectPolicy(
        delays: [.zero, .milliseconds(30), .milliseconds(60)], maxAttempts: 4, stableAfter: .zero,
        probeTimeout: .milliseconds(200))

    private func runtime(_ script: Script, policy: ReconnectPolicy? = nil, resumes: Bool = true, restored: Bool = false)
        -> SessionRuntime
    {
        SessionRuntime(
            policy: policy ?? quick, resumesRemoteSession: resumes, restored: restored, factory: script.factory,
            events: script.events)
    }

    private func screen(_ engine: GhosttyTerminalEngine) throws -> String {
        let state = try engine.makeRenderState()
        state.update(honoringRenderHold: false)
        return state.rows().map(\.text).joined(separator: "\n")
    }

    @Test func connectsAndShowsTheFirstConnection() async throws {
        let script = Script()
        let runtime = runtime(script)
        #expect(runtime.phase == .idle)
        #expect(runtime.snapshot.live == nil)
        runtime.start()
        try await eventually { runtime.phase == .connected }
        #expect(script.modes == [.initial])
        let snapshot = runtime.snapshot
        #expect(snapshot.live?.engine === script.all[0].engine)
        #expect(snapshot.liveIsCurrent)
        #expect(snapshot.transportState == .connected)
        #expect(!script.changes.values.isEmpty)
        runtime.start()
        #expect(script.all.count == 1)
    }

    @Test func reconnectsAfterALossAndSwapsTheEngineOnlyWhenConnected() async throws {
        let script = Script(failures: [nil, .connectionRefused])
        let runtime = runtime(script)
        runtime.start()
        try await eventually { runtime.phase == .connected }
        let first = script.all[0]
        first.transport.emit("marker-before")
        try await eventually { (try? screen(first.engine))?.contains("marker-before") == true }

        first.transport.drop(.connectionLost(detail: nil))
        // Attempt 1 fails (refused); the old screen is still what is shown.
        try await eventually { script.all.count >= 2 }
        #expect(runtime.snapshot.live?.engine === first.engine)
        #expect(try screen(first.engine).contains("marker-before"))

        // Attempt 2 connects after the backoff: a fresh engine takes over once it got its
        // first screen (this script sends none: after `firstFrameLimit`).
        try await eventually { runtime.phase == .connected && runtime.snapshot.liveIsCurrent }
        #expect(script.modes == [.initial, .automatic, .automatic])
        let third = script.all[2]
        let snapshot = runtime.snapshot
        #expect(snapshot.live?.engine === third.engine)
        #expect(snapshot.liveIsCurrent)
        #expect(try !screen(third.engine).contains("marker-before"), "a new engine: no stale content or modes")
        #expect(snapshot.notice == nil)

        // Input goes to the new transport.
        snapshot.live?.pump.sendInput(Array("x".utf8))
        try await eventually { third.transport.written == Array("x".utf8) }
    }

    @Test func eventsOfReplacedConnectionsAreDropped() async throws {
        let script = Script()
        let runtime = runtime(script)
        runtime.start()
        try await eventually { runtime.phase == .connected }
        let first = script.all[0]
        first.transport.drop(.connectionLost(detail: nil))
        try await eventually { script.all.count == 2 && runtime.phase == .connected }

        script.all[1].transport.emit("\u{1b}]2;new title\u{07}\u{1b}]52;c;bmV3\u{07}")
        try await eventually { script.titles.values == ["new title"] }
        try await eventually { script.clipboard.values == ["new"] }
    }

    @Test func remoteExitEndsWithoutReconnecting() async throws {
        let script = Script()
        let runtime = runtime(script)
        runtime.start()
        try await eventually { runtime.phase == .connected }
        script.all[0].transport.drop(.remoteClosed(exitStatus: 0))
        try await eventually { runtime.phase == .ended(exitStatus: 0) }
        try await Task.sleep(for: .milliseconds(150))
        #expect(script.all.count == 1, "no automatic attempt")
        #expect(runtime.snapshot.live?.engine === script.all[0].engine, "the last screen stays")

        runtime.userRetry()
        try await eventually { runtime.phase == .connected }
        #expect(script.modes == [.initial, .user])
    }

    @Test func authenticationFailureWaitsForTheUser() async throws {
        let script = Script(failures: [nil, .authenticationFailed])
        let runtime = runtime(script)
        runtime.start()
        try await eventually { runtime.phase == .connected }
        script.all[0].transport.drop(.connectionLost(detail: nil))
        try await eventually { runtime.phase == .needsUser(.authentication) }
        try await Task.sleep(for: .milliseconds(150))
        #expect(script.modes == [.initial, .automatic])
        runtime.userRetry()
        try await eventually { runtime.phase == .connected }
        #expect(script.modes.last == .user)
    }

    @Test func givesUpAfterTheConfiguredAttempts() async throws {
        let script = Script(failures: [nil] + Array(repeating: .connectionRefused, count: 10))
        let runtime = runtime(script)
        runtime.start()
        try await eventually { runtime.phase == .connected }
        script.all[0].transport.drop(.connectionLost(detail: nil))
        try await eventually {
            if case .needsUser(.gaveUp) = runtime.phase { return true }
            return false
        }
        #expect(script.all.count == 1 + 4)
    }

    @Test func aDeadConnectionIsFoundByTheProbeOnReturn() async throws {
        let script = Script()
        let runtime = runtime(script)
        runtime.start()
        try await eventually { runtime.phase == .connected }
        let first = script.all[0]

        runtime.backgrounded()
        // The connection died silently while the app was suspended.
        first.transport.setAnswersProbes(false)
        runtime.foregrounded()
        try await eventually { script.all.count == 2 && runtime.phase == .connected }
        #expect(first.transport.probeCalls == 1)
        #expect(script.modes == [.initial, .automatic])
        // The dead transport was closed.
        try await eventually { first.transport.isClosed }
    }

    @Test func aHealthyConnectionSurvivesTheProbe() async throws {
        let script = Script()
        let runtime = runtime(script)
        runtime.start()
        try await eventually { runtime.phase == .connected }
        runtime.backgrounded()
        runtime.foregrounded()
        runtime.networkChanged(satisfied: true)
        try await eventually { script.all[0].transport.probeCalls == 2 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(runtime.phase == .connected)
        #expect(script.all.count == 1)
    }

    @Test func offlinePausesAndTheNetworkResumes() async throws {
        let script = Script()
        let runtime = runtime(script)
        runtime.start()
        try await eventually { runtime.phase == .connected }
        runtime.networkChanged(satisfied: false)
        script.all[0].transport.drop(.connectionLost(detail: nil))
        try await eventually { runtime.phase == .offline }
        try await Task.sleep(for: .milliseconds(150))
        #expect(script.all.count == 1, "no attempt without a network")
        runtime.networkChanged(satisfied: true)
        try await eventually { runtime.phase == .connected }
        #expect(script.all.count == 2)
    }

    @Test func aLossInTheBackgroundIsHandledOnReturn() async throws {
        let script = Script()
        let runtime = runtime(script)
        runtime.start()
        try await eventually { runtime.phase == .connected }
        runtime.backgrounded()
        script.all[0].transport.drop(.connectionLost(detail: nil))
        try await eventually {
            if case .waiting = runtime.phase { return true }
            return false
        }
        try await Task.sleep(for: .milliseconds(150))
        #expect(script.all.count == 1)
        runtime.foregrounded()
        try await eventually { runtime.phase == .connected }
        #expect(script.all.count == 2)
    }

    @Test func aPlainShellReportsTheNewShellOnce() async throws {
        let script = Script()
        let runtime = runtime(script, resumes: false)
        runtime.start()
        try await eventually { runtime.phase == .connected }
        #expect(runtime.snapshot.notice == nil)
        script.all[0].transport.drop(.connectionLost(detail: nil))
        try await eventually { script.all.count == 2 && runtime.phase == .connected }
        #expect(runtime.snapshot.notice == .newShell)
        runtime.clearNotice()
        #expect(runtime.snapshot.notice == nil)
    }

    @Test func aRestoredSessionStartsWithoutPrompts() async throws {
        let script = Script()
        let runtime = runtime(script, restored: true)
        runtime.start()
        try await eventually { runtime.phase == .connected }
        #expect(script.modes == [.automatic])
    }

    @Test func closeStopsTheSession() async throws {
        let script = Script(failures: [nil, .connectionRefused, .connectionRefused, .connectionRefused])
        let policy = ReconnectPolicy(delays: [.zero, .seconds(30)], maxAttempts: 5, stableAfter: .zero)
        let runtime = runtime(script, policy: policy)
        runtime.start()
        try await eventually { runtime.phase == .connected }
        script.all[0].transport.drop(.connectionLost(detail: nil))
        try await eventually {
            if case .waiting = runtime.phase { return true }
            return false
        }
        runtime.close()
        #expect(runtime.phase == .idle)
        try await Task.sleep(for: .milliseconds(100))
        #expect(script.all.count == 2)
        #expect(!runtime.snapshot.liveIsCurrent)
    }

    @Test func newAttemptsUseTheLatestSize() async throws {
        let script = Script()
        let runtime = runtime(script)
        runtime.setSize(TerminalSize(cols: 100, rows: 40))
        runtime.start()
        try await eventually { runtime.phase == .connected }
        #expect(script.all[0].engine.size == TerminalSize(cols: 100, rows: 40))
        runtime.setSize(TerminalSize(cols: 60, rows: 20))
        script.all[0].transport.drop(.connectionLost(detail: nil))
        try await eventually { script.all.count == 2 && runtime.phase == .connected }
        #expect(script.all[1].engine.size == TerminalSize(cols: 60, rows: 20))
    }
}
