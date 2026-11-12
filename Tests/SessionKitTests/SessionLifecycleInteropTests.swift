import Foundation
import Synchronization
import TerminalCore
import Testing
import Transport

@testable import SessionKit

/// M5 against the docker test server: a session that loses its connection comes back by
/// itself and Zellij re-attaches, and the Zellij session picker's listing works with the
/// real `zellij`.
///
/// Runs only with `MOSHAMMER_INTEROP=1` and the server from `docker/` up. The tests create
/// Zellij sessions with unique names and remove only those.
@Suite(
    .enabled(if: ProcessInfo.processInfo.environment["MOSHAMMER_INTEROP"] == "1"), .serialized,
    .timeLimit(.minutes(3)))
struct SessionLifecycleInteropTests {
    static let connection = SSHConnectionConfig(
        host: "127.0.0.1", port: SessionInteropTests.port, user: "tester", authMethods: [.password(.fixed("tester"))],
        connectTimeout: .seconds(10), authenticationTimeout: .seconds(20))

    static func verifier() -> TrustOnFirstUseVerifier {
        TrustOnFirstUseVerifier(store: InMemoryKnownHostsStore()) { _ in true }
    }

    /// Runs a command on its own connection, in a login shell like startup commands.
    @discardableResult
    static func run(_ command: String) async throws -> SSHExecResult {
        try await SSHExec.run(
            SSHStartupCommand(command).execString, config: connection, hostKeyVerifier: verifier(),
            options: SSHExecOptions(timeout: .seconds(20)))
    }

    static func listSessions() async throws -> ZellijSessionListing {
        let result = try await SSHExec.run(
            ZellijSessions.listCommand, config: connection, hostKeyVerifier: verifier(),
            options: SSHExecOptions(timeout: .seconds(20)))
        return ZellijSessions.parse(
            stdout: result.stdoutText, stderr: result.stderrText, exitStatus: result.exitStatus)
    }

    /// Only this test's session: other users of the test server keep theirs.
    static func removeZellijSession(_ name: String) async {
        let quoted = SSHShellQuoting.singleQuoted(name)
        _ = try? await run("zellij kill-session \(quoted); zellij delete-session --force \(quoted); true")
    }

    /// Builds real SSH connections and remembers the transports, so the test can reach
    /// into "its" connection.
    final class Connector: Sendable {
        let transports = Mutex<[SSHTransport]>([])
        let startup: String?

        init(startup: String?) {
            self.startup = startup
        }

        var factory: SessionConnectionFactory {
            SessionConnectionFactory { [self] _, size, callbacks in
                guard let engine = try? GhosttyTerminalEngine(cols: size.cols, rows: size.rows) else {
                    return .failure(.invalidConfiguration(detail: "engine"))
                }
                let transport = SSHTransport(
                    connection: SessionLifecycleInteropTests.connection,
                    terminal: SSHTerminalConfig(
                        cols: size.cols, rows: size.rows, startupCommand: startup.map { SSHStartupCommand($0) }),
                    hostKeyVerifier: SessionLifecycleInteropTests.verifier())
                transports.withLock { $0.append(transport) }
                return .success(
                    SessionConnection(
                        engine: engine,
                        pump: TerminalSessionPump(
                            engine: engine, transport: transport, initialSize: size, callbacks: callbacks)))
            }
        }

        var count: Int { transports.withLock { $0.count } }
        var last: SSHTransport? { transports.withLock { $0.last } }
    }

    static func screen(_ connection: SessionConnection?) -> String {
        guard let connection, let state = try? connection.engine.makeRenderState() else { return "" }
        state.update(honoringRenderHold: false)
        return state.rows().map(\.text).joined(separator: "\n")
    }

    static func waitForScreen(
        _ runtime: SessionRuntime, containing text: String, timeout: Duration = .seconds(30)
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !screen(runtime.snapshot.live).contains(text) {
            if ContinuousClock.now > deadline {
                Issue.record("the screen never showed the expected text")
                throw TimedOut()
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    static func type(_ text: String, into runtime: SessionRuntime) {
        guard let live = runtime.snapshot.live else { return }
        var input = InputController(encoder: live.engine)
        live.pump.perform(input.insertText(text))
    }

    /// The whole point of M5's lifecycle: the server-side end of the connection is killed
    /// (as a NAT timeout or a suspended app would leave it), the session notices,
    /// reconnects by itself, runs the startup command again, and Zellij shows what was
    /// there before. The session name has a space and a quote, so the quoting of
    /// `ZellijSessions.attachOrCreateCommand` is exercised through two shells.
    @Test func aKilledConnectionComesBackAndZellijReattaches() async throws {
        let name = "m5 it's \(UInt32.random(in: 0..<UInt32.max))"
        let command = try ZellijSessions.attachOrCreateCommand(name: name)
        let connector = Connector(startup: command)
        let runtime = SessionRuntime(
            resumesRemoteSession: true, size: TerminalSize(cols: 100, rows: 30), factory: connector.factory)
        do {
            runtime.start()
            try await eventually(timeout: .seconds(30)) { runtime.phase == .connected || runtime.phase.isSettled }
            #expect(runtime.phase == .connected)
            let firstEngine = runtime.snapshot.live?.engine

            // Zellij is up (its status bar), its first-run tip is dismissed, a marker is typed.
            try await Self.waitForScreen(runtime, containing: "Zellij")
            try await Task.sleep(for: .seconds(1))
            runtime.snapshot.live?.pump.sendInput([0x1b])
            try await Task.sleep(for: .milliseconds(500))
            let marker = "marker-\(UInt32.random(in: 0..<UInt32.max))"
            Self.type("echo \(marker)\n", into: runtime)
            try await Self.waitForScreen(runtime, containing: marker)

            // The session exists under exactly the name we asked for.
            guard case .sessions(let listed) = try await Self.listSessions() else {
                Issue.record("listing failed")
                return
            }
            #expect(listed.contains { $0.name == name })

            // Kill this connection's sshd process on the server (the exec shell's parent).
            let transport = try #require(connector.last)
            _ = try? await transport.exec("kill -9 $PPID", options: SSHExecOptions(timeout: .seconds(5)))

            // The session re-establishes itself: a second connection, a fresh engine.
            try await eventually(timeout: .seconds(40)) {
                connector.count >= 2 && runtime.phase == .connected && runtime.snapshot.liveIsCurrent
                    && runtime.snapshot.live?.engine !== firstEngine
            }
            #expect(runtime.snapshot.notice == nil, "Zellij resumes: not a new shell")
            // Zellij re-attached and repainted what was on screen before.
            try await Self.waitForScreen(runtime, containing: marker)

            // And it is usable.
            let second = "again-\(UInt32.random(in: 0..<UInt32.max))"
            Self.type("echo \(second)\n", into: runtime)
            try await Self.waitForScreen(runtime, containing: second)
        } catch {
            runtime.close()
            await Self.removeZellijSession(name)
            throw error
        }
        runtime.close()
        await Self.removeZellijSession(name)
    }

    /// OSC 52 with real programs (PLAN M7): inside Zellij 0.45, a program's own OSC 52
    /// reaches us, and Zellij's "copy last command output" (scroll mode, `c`) arrives as
    /// OSC 52 too. Neither makes the pump write a clipboard reply.
    @Test func osc52ArrivesThroughZellij() async throws {
        let name = "m7-clip-\(UInt32.random(in: 0..<UInt32.max))"
        let connector = Connector(startup: try ZellijSessions.attachOrCreateCommand(name: name))
        let copied = Recorder<String>()
        let runtime = SessionRuntime(
            resumesRemoteSession: true, size: TerminalSize(cols: 100, rows: 30), factory: connector.factory,
            events: .init(onClipboardWrite: { copied.append($0.text ?? "<clear>") }))
        do {
            runtime.start()
            try await eventually(timeout: .seconds(30)) { runtime.phase == .connected || runtime.phase.isSettled }
            try await Self.waitForScreen(runtime, containing: "Zellij")
            try await Task.sleep(for: .seconds(1))
            runtime.snapshot.live?.pump.sendInput([0x1b])
            try await Task.sleep(for: .milliseconds(500))

            // The one-liner from the manual test.
            Self.type("printf '\\e]52;c;%s\\a' \"$(printf 'hello from osc52' | base64)\"\n", into: runtime)
            try await eventually(timeout: .seconds(15)) { copied.values.contains("hello from osc52") }

            // A read request through Zellij: no event, and nothing typed back into the shell.
            let before = copied.values.count
            Self.type("printf '\\e]52;c;?\\a'; echo read-done\n", into: runtime)
            try await Self.waitForScreen(runtime, containing: "read-done")
            try await Task.sleep(for: .milliseconds(500))
            #expect(copied.values.count == before)
            #expect(!Self.screen(runtime.snapshot.live).contains("aGVsbG8gZnJvbSBvc2M1Mg"))
        } catch {
            runtime.close()
            await Self.removeZellijSession(name)
            throw error
        }
        runtime.close()
        await Self.removeZellijSession(name)
    }

    /// A probe finds a connection that died without a word (the server-side process is
    /// frozen: TCP stays up, nothing answers), and the session reconnects without waiting
    /// for a keepalive or TCP timeout.
    @Test func aSilentlyDeadConnectionIsFoundByTheProbeOnReturn() async throws {
        let connector = Connector(startup: nil)
        let runtime = SessionRuntime(
            policy: ReconnectPolicy(probeTimeout: .seconds(1)), resumesRemoteSession: false,
            factory: connector.factory)
        runtime.start()
        try await eventually(timeout: .seconds(30)) { runtime.phase == .connected || runtime.phase.isSettled }
        #expect(runtime.phase == .connected)
        let firstEngine = runtime.snapshot.live?.engine
        let transport = try #require(connector.last)
        let pidText = try await transport.exec("echo $PPID").stdoutText
        let pid = try #require(Int(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))

        runtime.backgrounded()
        _ = try? await transport.exec("kill -STOP \(pid)", options: SSHExecOptions(timeout: .seconds(2)))
        let start = ContinuousClock.now
        runtime.foregrounded()
        // (The second connection may exist before the first is given up: it is prepared on
        // speculation while the probe runs. The swap of the engine is the reconnect.)
        try await eventually(timeout: .seconds(20)) {
            connector.count == 2 && runtime.phase == .connected && runtime.snapshot.liveIsCurrent
                && runtime.snapshot.live?.engine !== firstEngine
        }
        #expect(ContinuousClock.now - start < .seconds(10), "probe timeout plus one connect, not a TCP timeout")
        // A plain shell cannot be resumed: the session says so.
        #expect(runtime.snapshot.notice == .newShell)

        runtime.close()
        // Let the frozen process notice the closed connection and exit.
        _ = try? await SSHExec.run("kill -CONT \(pid); true", config: Self.connection, hostKeyVerifier: Self.verifier())
    }

    /// A shell that exits ends the session; it is not reconnected.
    @Test func remoteExitIsNotReconnected() async throws {
        let connector = Connector(startup: nil)
        let runtime = SessionRuntime(resumesRemoteSession: false, factory: connector.factory)
        runtime.start()
        try await eventually(timeout: .seconds(30)) { runtime.phase == .connected || runtime.phase.isSettled }
        try await Self.waitForScreen(runtime, containing: "$")
        Self.type("exit 3\n", into: runtime)
        try await eventually(timeout: .seconds(15)) { runtime.phase == .ended(exitStatus: 3) }
        try await Task.sleep(for: .seconds(2))
        #expect(connector.count == 1)
        #expect(runtime.phase == .ended(exitStatus: 3))
        runtime.close()
    }

    /// The picker's listing against the real zellij: two sessions created, listed, parsed,
    /// removed again; and "no sessions" as zellij really reports it.
    @Test func listsRealZellijSessions() async throws {
        let suffix = UInt32.random(in: 0..<UInt32.max)
        let names = ["m5-list-a-\(suffix)", "m5 list b \(suffix)"]
        do {
            for name in names {
                let quoted = SSHShellQuoting.singleQuoted(try ZellijSessions.validateName(name).get())
                // `-b`: create in the background (no terminal on an exec channel).
                let result = try await Self.run("zellij attach -b -c \(quoted)")
                #expect(result.exitStatus == 0)
            }
            try await Task.sleep(for: .seconds(1))
            guard case .sessions(let sessions) = try await Self.listSessions() else {
                Issue.record("listing failed")
                return
            }
            for name in names {
                let found = sessions.first { $0.name == name }
                #expect(found != nil, "session listed under its exact name")
                #expect(found?.isExited == false)
                #expect(found?.isCurrent == false)
                #expect(found?.createdAgo?.hasSuffix("s") == true)
            }
        } catch {
            for name in names { await Self.removeZellijSession(name) }
            throw error
        }
        for name in names { await Self.removeZellijSession(name) }

        // Ours are gone again.
        if case .sessions(let after) = try await Self.listSessions() {
            #expect(!after.contains { names.contains($0.name) })
        } else {
            Issue.record("listing failed after cleanup")
        }
    }

    @Test func aMissingZellijIsRecognised() async throws {
        // The same command with a PATH that has no zellij.
        let result = try await SSHExec.run(
            "PATH=/nonexistent " + SSHShellQuoting.singleQuoted("/bin/sh") + " -c 'zellij list-sessions -n'",
            config: Self.connection, hostKeyVerifier: Self.verifier())
        #expect(
            ZellijSessions.parse(stdout: result.stdoutText, stderr: result.stderrText, exitStatus: result.exitStatus)
                == .zellijMissing)
    }
}
