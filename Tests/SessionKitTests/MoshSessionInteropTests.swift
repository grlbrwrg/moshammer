import Foundation
import KeyStore
import MoshKit
import MoshammerConfig
import Synchronization
import TerminalCore
import Testing
import Transport

@testable import SessionKit

/// M6 app side against the docker test server (stock mosh-server 1.4, Zellij): a Mosh
/// profile's session through the real `SessionRuntime`, `MoshSessionTransport` and
/// `MoshTransport`, into the real engine.
///
/// Runs only with `MOSHAMMER_INTEROP=1` and the server from `docker/` up (SSH on
/// 127.0.0.1:2222, UDP 61001–61011 forwarded). Every `mosh-server` these tests start
/// carries a unique tag in its command line; only those are killed, and only the Zellij
/// sessions created here are removed.
@Suite(
    .enabled(if: ProcessInfo.processInfo.environment["MOSHAMMER_INTEROP"] == "1"), .serialized,
    .timeLimit(.minutes(4)))
struct MoshSessionInteropTests {
    typealias SSH = SessionLifecycleInteropTests

    static let forwardedPorts = UDPPortRange(61001, 61011)
    /// Not forwarded by the container: UDP sent there never reaches a mosh-server.
    static let blockedPorts = UDPPortRange(61020, 61021)

    static func tag() -> String { "mshm-\(UInt32.random(in: 0..<UInt32.max))" }

    /// `mosh-server` under another process name (a symlink in the test user's home), set
    /// as the profile's `server_command`. The MoshKit interop tests count and kill
    /// processes named exactly `mosh-server`; when both suites run at the same time,
    /// neither sees the other's servers.
    static func serverCommand() async throws -> String {
        let result = try await SSH.run(
            "mkdir -p \"$HOME/.mshm\" && ln -sf \"$(command -v mosh-server)\" \"$HOME/.mshm/mosh-server-sk\" "
                + "&& printf %s \"$HOME/.mshm/mosh-server-sk\"")
        let path = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.exitStatus == 0, path.hasPrefix("/") else { throw TimedOut() }
        return path
    }

    /// One session of a "profile", across attempts and across "processes" (rigs that share
    /// the secret storage but not the store, as two runs of the app would).
    final class Rig: Sendable {
        let settings: MoshSettings
        let startup: SSHStartupCommand?
        let resumes: Bool
        let options: MoshOptions
        let password: String
        let storage: InMemorySecretStorage
        let store: MoshSnapshotStore
        let key: String
        let transports = Mutex<[MoshSessionTransport]>([])
        let titles = Recorder<String>()
        let copied = Recorder<String>()
        let bells = Recorder<Bool>()

        /// - Parameter startup: the session's startup command; `nil` = login shell.
        init(
            startup: String?, serverCommand: String, resumes: Bool? = nil,
            ports: UDPPortRange = MoshSessionInteropTests.forwardedPorts, options: MoshOptions = MoshOptions(), password: String = "tester",
            storage: InMemorySecretStorage = InMemorySecretStorage(), key: String = UUID().uuidString
        ) {
            settings = MoshSettings(serverCommand: serverCommand, udpPortRange: ports)
            self.startup = startup.map { SSHStartupCommand($0) }
            self.resumes = resumes ?? (startup != nil)
            self.options = options
            self.password = password
            self.storage = storage
            store = MoshSnapshotStore(storage: storage)
            self.key = key
        }

        var count: Int { transports.withLock { $0.count } }
        var last: MoshSessionTransport? { transports.withLock { $0.last } }

        var factory: SessionConnectionFactory {
            SessionConnectionFactory(resumeStrategy: .resumeInPlace) { [self] _, size, callbacks in
                guard let engine = try? GhosttyTerminalEngine(cols: size.cols, rows: size.rows) else {
                    return .failure(.invalidConfiguration(detail: "engine"))
                }
                var connection = SSH.connection
                connection.authMethods = [.password(.fixed(password))]
                // What the app's provider builds for a Mosh profile.
                let transport = MoshSessionTransport(
                    legs: .live(
                        connection: connection,
                        server: MoshSessionPolicy.serverConfig(settings: settings, startup: startup),
                        terminal: SSHTerminalConfig(cols: size.cols, rows: size.rows, startupCommand: startup),
                        hostKeyVerifier: SSH.verifier(), options: options),
                    resumesRemoteSession: resumes, snapshots: store, snapshotKey: key)
                transports.withLock { $0.append(transport) }
                return .success(
                    SessionConnection(
                        engine: engine,
                        pump: TerminalSessionPump(
                            engine: engine, transport: transport, initialSize: size, callbacks: callbacks),
                        resumable: transport))
            }
        }

        func runtime(restored: Bool = false, size: TerminalSize = TerminalSize(cols: 100, rows: 30)) -> SessionRuntime {
            SessionRuntime(
                resumesRemoteSession: resumes, restored: restored, size: size, factory: factory,
                events: .init(
                    onTitle: { [titles] in titles.append($0) }, onBell: { [bells] in bells.append(true) },
                    onClipboardWrite: { [copied] in copied.append($0.text ?? "<clear>") }))
        }
    }

    // MARK: Server-side helpers

    /// The mosh-servers whose command line carries `tag`. The bracket keeps the pattern
    /// from matching the shell that runs it.
    static func pattern(_ tag: String) -> String {
        let head = tag.dropLast()
        let last = tag.suffix(1)
        return "mosh-serve[r]-sk .*\(head)[\(last)]"
    }

    static func serverCount(_ tag: String) async throws -> Int {
        let result = try await SSH.run("pgrep -f -c '\(pattern(tag))'; true")
        return Int(result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
    }

    static func killServers(_ tag: String, signal: String = "KILL") async {
        _ = try? await SSH.run("pkill -\(signal) -f '\(pattern(tag))'; true")
    }

    static func connect(_ runtime: SessionRuntime, timeout: Duration = .seconds(40)) async throws {
        runtime.start()
        try await eventually(timeout: timeout) { runtime.phase == .connected || runtime.phase.isSettled }
        #expect(runtime.phase == .connected)
    }

    /// Zellij is up and its first-run tip is out of the way.
    static func settleZellij(_ runtime: SessionRuntime) async throws {
        try await SSH.waitForScreen(runtime, containing: "Zellij")
        try await Task.sleep(for: .seconds(1))
        runtime.snapshot.live?.pump.sendInput([0x1b])
        try await Task.sleep(for: .milliseconds(500))
    }

    static func typeMarker(_ prefix: String, into runtime: SessionRuntime) async throws -> String {
        let marker = "\(prefix)-\(UInt32.random(in: 0..<UInt32.max))"
        SSH.type("echo \(marker)\n", into: runtime)
        try await SSH.waitForScreen(runtime, containing: marker)
        return marker
    }

    /// Ends the session's server through the runtime and waits for it to be gone.
    static func closeAndWait(_ runtime: SessionRuntime, tag: String) async {
        runtime.close()
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline, (try? await serverCount(tag)) ?? 0 > 0 {
            try? await Task.sleep(for: .milliseconds(200))
        }
        await killServers(tag)
    }

    // MARK: Tests

    /// The M6 story in one session: a Mosh profile with a Zellij startup command connects
    /// (login-shell PATH, truecolor), is typed into, survives a return from the background
    /// without a reconnect, and after the "process died" is resumed from the stored
    /// snapshot into a fresh engine, which gets a full repaint.
    @Test func connectRoamAndResumeAfterProcessDeath() async throws {
        let tag = Self.tag()
        let command = try ZellijSessions.attachOrCreateCommand(name: tag)
        let rig = Rig(startup: command, serverCommand: try await Self.serverCommand())
        var runtime: SessionRuntime? = rig.runtime()
        do {
            let first = try #require(runtime)
            try await Self.connect(first)
            #expect(rig.last?.isRoaming == true)
            #expect(rig.last?.fallback == nil)
            #expect(first.snapshot.link == SessionLinkState(silentSince: nil, networkAvailable: true))
            #expect(try await Self.serverCount(tag) == 1)
            // Stored before anything was typed.
            #expect(await rig.store.hasSnapshot(rig.key))

            try await Self.settleZellij(first)
            let marker = try await Self.typeMarker("first", into: first)
            // The startup command ran in the login shell with the session's environment.
            SSH.type("echo ct=$COLORTERM term=$TERM\n", into: first)
            try await SSH.waitForScreen(first, containing: "ct=truecolor term=")

            // OSC 52 from a program inside Zellij arrives through mosh-server (selection `c`).
            SSH.type("printf '\\033]52;c;%s\\007' \"$(printf 'zellij via mosh' | base64)\"\n", into: first)
            try await eventually(timeout: .seconds(15)) { rig.copied.values.contains("zellij via mosh") }

            // Back from the background: the socket is replaced, nothing else happens.
            let engine = first.snapshot.live?.engine
            first.backgrounded()
            try await Task.sleep(for: .milliseconds(300))
            first.foregrounded()
            let afterReturn = try await Self.typeMarker("roamed", into: first)
            #expect(rig.count == 1, "no new connection")
            #expect(first.snapshot.live?.engine === engine)
            #expect(first.phase == .connected)
            #expect(try await Self.serverCount(tag) == 1)

            // A network change: the same.
            first.networkChanged(satisfied: false)
            first.networkChanged(satisfied: true)
            _ = try await Self.typeMarker("path", into: first)
            #expect(rig.count == 1)

            // The process dies: no shutdown reaches the server, the snapshot stays.
            await rig.last?.detach()
            runtime = nil
            #expect(try await Self.serverCount(tag) == 1, "the server lives on")
            #expect(await rig.store.hasSnapshot(rig.key))

            // The next process: same storage, same key from sessions.json, a new engine
            // at another size.
            let next = Rig(
                startup: command, serverCommand: try await Self.serverCommand(), storage: rig.storage, key: rig.key)
            let second = next.runtime(restored: true, size: TerminalSize(cols: 90, rows: 28))
            runtime = second
            try await Self.connect(second)
            #expect(next.last?.continuedRemoteSession == true, "resumed, not bootstrapped")
            #expect(try await Self.serverCount(tag) == 1, "no second server")
            // The repaint brings back what was on screen, in the new engine and size.
            try await SSH.waitForScreen(second, containing: afterReturn)
            #expect(SSH.screen(second.snapshot.live).contains(marker))
            #expect(second.snapshot.live?.engine.size == TerminalSize(cols: 90, rows: 28))
            // And it takes input.
            _ = try await Self.typeMarker("resumed", into: second)
            // A fresh snapshot replaced the one that was resumed.
            let stored = try #require(await next.store.peek(next.key))
            #expect(stored.cols == 90 && stored.rows == 28)

            await Self.closeAndWait(second, tag: tag)
            #expect(try await Self.serverCount(tag) == 0, "closing the session ended its server")
            #expect(await !next.store.hasSnapshot(next.key))
        } catch {
            runtime?.close()
            await Self.killServers(tag)
            await SSH.removeZellijSession(tag)
            throw error
        }
        await SSH.removeZellijSession(tag)
    }

    /// The server is killed on the host. Through the container's port forwarder no ICMP
    /// comes back, so the session notices by silence (a short `silenceTimeout` here; on a
    /// direct path "port unreachable" says so within a second). A Zellij profile then
    /// starts a new Mosh session by itself and Zellij shows what was there.
    @Test func aKilledServerMeansANewSessionForAZellijProfile() async throws {
        let tag = Self.tag()
        let rig = Rig(
            startup: try ZellijSessions.attachOrCreateCommand(name: tag),
            serverCommand: try await Self.serverCommand(),
            options: MoshOptions(noContactThreshold: .seconds(2), silenceTimeout: .seconds(6)))
        let runtime = rig.runtime()
        do {
            try await Self.connect(runtime)
            try await Self.settleZellij(runtime)
            let marker = try await Self.typeMarker("before-kill", into: runtime)
            let firstEngine = runtime.snapshot.live?.engine

            await Self.killServers(tag)
            // First "no contact", with the session still connected…
            try await eventually(timeout: .seconds(10)) {
                runtime.snapshot.link?.silentSince != nil || rig.count >= 2
            }
            // …then a new session: second bootstrap, fresh engine, no prompt needed.
            try await eventually(timeout: .seconds(60)) {
                rig.count >= 2 && runtime.phase == .connected && runtime.snapshot.liveIsCurrent
                    && runtime.snapshot.live?.engine !== firstEngine
            }
            #expect(rig.last?.isRoaming == true)
            #expect(rig.last?.continuedRemoteSession == false)
            #expect(runtime.snapshot.notice == nil)
            try await SSH.waitForScreen(runtime, containing: marker)
            _ = try await Self.typeMarker("after-kill", into: runtime)
            #expect(try await Self.serverCount(tag) == 1)
        } catch {
            runtime.close()
            await Self.killServers(tag)
            await SSH.removeZellijSession(tag)
            throw error
        }
        await Self.closeAndWait(runtime, tag: tag)
        await SSH.removeZellijSession(tag)
    }

    /// The same for a plain shell: it cannot be brought back, so the session ends and says
    /// so; Reopen is a new shell.
    @Test func aKilledServerEndsAPlainShell() async throws {
        let tag = Self.tag()
        // The tag makes the server findable; the shell is still a plain login shell.
        let rig = Rig(
            startup: ": \(tag); exec \"$SHELL\" -l", serverCommand: try await Self.serverCommand(), resumes: false,
            options: MoshOptions(noContactThreshold: .seconds(2), silenceTimeout: .seconds(6)))
        let runtime = rig.runtime()
        do {
            try await Self.connect(runtime)
            _ = try await Self.typeMarker("shell", into: runtime)
            await Self.killServers(tag)
            try await eventually(timeout: .seconds(20)) { runtime.phase == .remoteEnded(.serverGone) }
            #expect(rig.count == 1, "no automatic new shell")
            #expect(runtime.phase.chip(now: .now)?.text == "Session ended on the server")
            #expect(await !rig.store.hasSnapshot(rig.key))

            runtime.userRetry()
            try await eventually(timeout: .seconds(30)) { runtime.phase == .connected }
            _ = try await Self.typeMarker("reopened", into: runtime)
        } catch {
            runtime.close()
            await Self.killServers(tag)
            throw error
        }
        await Self.closeAndWait(runtime, tag: tag)
    }

    /// PLAN risk table: UDP does not get through (here: a port range the container does
    /// not forward). The session opens over SSH with the same startup command, says why,
    /// and the server that was started in vain is ended instead of waiting 60 s.
    @Test func blockedUDPFallsBackToSSHAndSaysWhy() async throws {
        let tag = Self.tag()
        let rig = Rig(
            startup: ": \(tag); exec \"$SHELL\" -l", serverCommand: try await Self.serverCommand(), resumes: false,
            ports: Self.blockedPorts,
            options: MoshOptions(udpConnectTimeout: .seconds(4)))
        let runtime = rig.runtime()
        do {
            try await Self.connect(runtime)
            let snapshot = runtime.snapshot
            #expect(snapshot.fallback?.notice == "Mosh unreachable (UDP blocked?) — using SSH")
            #expect(snapshot.link == nil)
            #expect(rig.count == 1, "one attempt: the fallback happens inside it")
            #expect(rig.last?.isRoaming == false)
            #expect(await !rig.store.hasSnapshot(rig.key))
            // The same startup command ran over SSH, and the session works.
            _ = try await Self.typeMarker("over-ssh", into: runtime)
            // The stray server is gone long before its own 60 s.
            let deadline = ContinuousClock.now + .seconds(10)
            while try await Self.serverCount(tag) > 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(200))
            }
            #expect(try await Self.serverCount(tag) == 0)

            // "Retry Mosh" while UDP is still blocked: SSH again, with the reason again.
            runtime.restart()
            try await eventually(timeout: .seconds(40)) { rig.count == 2 && runtime.phase == .connected }
            #expect(runtime.snapshot.fallback != nil)
            _ = try await Self.typeMarker("still-ssh", into: runtime)
        } catch {
            runtime.close()
            await Self.killServers(tag)
            throw error
        }
        runtime.close()
        await Self.killServers(tag)
    }

    @Test func aMissingMoshServerFallsBackWithItsOwnReason() async throws {
        let rig = Rig(startup: nil, serverCommand: "/nonexistent/mosh-server")
        let runtime = rig.runtime()
        defer { runtime.close() }
        try await Self.connect(runtime)
        #expect(runtime.snapshot.fallback?.notice == "mosh-server not found on the host — using SSH")
        _ = try await Self.typeMarker("no-mosh", into: runtime)
    }

    @Test func aWrongPasswordNeverFallsBack() async throws {
        let rig = Rig(startup: nil, serverCommand: "mosh-server", password: "wrong-password")
        let runtime = rig.runtime()
        defer { runtime.close() }
        runtime.start()
        try await eventually(timeout: .seconds(30)) { runtime.phase.isSettled }
        #expect(runtime.phase == .needsUser(.authentication))
        #expect(rig.count == 1)
        #expect(rig.last?.fallback == nil)
    }

    /// What reaches the app through stock mosh-server 1.4, which re-synthesizes the screen,
    /// so only what it models gets through (`docs/mosh.md`, "What the server passes on"):
    /// the bell, OSC 52 for the clipboard selection `c` (a read request too, which is
    /// never honoured), resizes, bracketed paste mode. Printed, not asserted, because they
    /// are the server's business: titles and the other OSC 52 selections.
    @Test func bellClipboardResizeAndModesThroughMosh() async throws {
        let tag = Self.tag()
        let rig = Rig(
            startup: ": \(tag); exec \"$SHELL\" -l", serverCommand: try await Self.serverCommand(), resumes: false)
        let runtime = rig.runtime()
        do {
            try await Self.connect(runtime)
            _ = try await Self.typeMarker("ready", into: runtime)

            // Titles: stock mosh-server 1.4 does not pass OSC 0/1/2 on (docs/mosh.md).
            for (code, name) in [("2", "window"), ("1", "icon"), ("0", "both")] {
                let title = "t\(code)-\(tag)"
                // Held for a moment: Mosh synchronizes the newest title, and the prompt
                // sets its own right after the command.
                SSH.type("printf '\\033]\(code);\(title)\\007'; sleep 1; echo title-\(code)-done\n", into: runtime)
                try await SSH.waitForScreen(runtime, containing: "title-\(code)-done")
                try await Task.sleep(for: .milliseconds(300))
                print("OSC \(code) (\(name) title) through mosh-server: \(rig.titles.values.contains(title) ? "arrives" : "dropped") \(rig.titles.values)")
            }

            SSH.type("printf '\\a'\n", into: runtime)
            try await eventually(timeout: .seconds(10)) { !rig.bells.values.isEmpty }

            SSH.type("printf '\\033]52;c;%s\\007' \"$(printf 'via mosh' | base64)\"\n", into: runtime)
            try await eventually(timeout: .seconds(10)) { rig.copied.values.contains("via mosh") }

            // A read request: no event, nothing typed back.
            let before = rig.copied.values.count
            SSH.type("printf '\\033]52;c;?\\007'; echo read-done\n", into: runtime)
            try await SSH.waitForScreen(runtime, containing: "read-done")
            try await Task.sleep(for: .milliseconds(500))
            #expect(rig.copied.values.count == before)

            // Other selections (primary, and the empty selection parameter that tmux and
            // others send): recorded for docs/mosh.md.
            for (selection, text) in [("p", "primary sel"), ("", "empty sel"), ("s", "select sel")] {
                let count = rig.copied.values.count
                SSH.type(
                    "printf '\\033]52;\(selection);%s\\007' \"$(printf '\(text)' | base64)\"; echo sent-\(selection)-done\n",
                    into: runtime)
                try await SSH.waitForScreen(runtime, containing: "sent-\(selection)-done")
                try await Task.sleep(for: .seconds(1))
                let arrived = rig.copied.values.count > count
                print("OSC 52 through mosh-server, selection \"\(selection)\": \(arrived ? "arrives" : "dropped")")
            }

            // A resize reaches the remote program.
            runtime.snapshot.live?.pump.resize(cols: 77, rows: 21, cellWidthPx: 8, cellHeightPx: 16)
            try await Task.sleep(for: .milliseconds(500))
            SSH.type("clear; stty size\n", into: runtime)
            try await SSH.waitForScreen(runtime, containing: "21 77")

            // Bracketed paste mode set by the remote program is visible to the engine.
            SSH.type("printf '\\033[?2004h'; echo bp-on\n", into: runtime)
            try await SSH.waitForScreen(runtime, containing: "bp-on")
            let engine = try #require(runtime.snapshot.live?.engine)
            try await Task.sleep(for: .milliseconds(500))
            print("bracketed paste mode through mosh-server: \(engine.modes.bracketedPaste ? "on" : "not forwarded")")
        } catch {
            runtime.close()
            await Self.killServers(tag)
            throw error
        }
        await Self.closeAndWait(runtime, tag: tag)
    }

    /// Wide characters and emoji: mosh-server addresses cells by its own count, so the
    /// engine has to put every character where the server thinks it is (PLAN M6 device
    /// check, done here with the real engine). Each sample is printed followed by `|`; the
    /// server reports its cursor column (CPR is answered by mosh-server itself), and the
    /// `|` must be in that cell of the engine's row.
    @Test func wideAndEmojiCellsAreWhereTheServerCountsThem() async throws {
        let samples: [(name: String, text: String)] = [
            ("cjk", "日本語"), ("smile", "🙂"), ("combining", "e\u{301}"), ("family", "👨‍👩‍👧"),
            ("heartvs16", "❤️"), ("heartplain", "❤"), ("check", "✅"), ("skintone", "👍🏽"), ("circled", "①"),
            ("hangul", "가"), ("keycap", "1️⃣"), ("zwjprof", "👩‍💻"), ("warnvs16", "⚠️"), ("devanagari", "नमस्ते"),
            ("jamo", "\u{1112}\u{1161}\u{11ab}"), ("boxdraw", "┌─┐"), ("nerd", "\u{e0b0}\u{f115}"), ("arabic", "سلام"),
            // Known difference: the server counts a flag as 2 cells, the engine (without
            // clustering) as 4. Reported, not asserted.
            ("flag", "🇩🇪"),
        ]
        let tag = Self.tag()
        var script = ""
        for sample in samples {
            script +=
                "printf '%s|' '\(sample.text)'; IFS='[;' read -rsdR -p $'\\033[6n' _ r c; "
                + "printf '\\n\(sample.name) col=%s\\n' \"$c\"\n"
        }
        _ = try await SSHExec.run(
            "cat > /tmp/\(tag).sh <<'MSHMEOF'\n\(script)MSHMEOF", config: SSH.connection,
            hostKeyVerifier: SSH.verifier())
        let rig = Rig(
            startup: ": \(tag); exec \"$SHELL\" -l", serverCommand: try await Self.serverCommand(), resumes: false)
        let runtime = rig.runtime(size: TerminalSize(cols: 100, rows: 60))
        do {
            try await Self.connect(runtime)
            SSH.type("clear; bash /tmp/\(tag).sh; echo all-done; rm /tmp/\(tag).sh\n", into: runtime)
            try await SSH.waitForScreen(runtime, containing: "all-done")
            try await Task.sleep(for: .milliseconds(500))
            let engine = try #require(runtime.snapshot.live?.engine)
            let state = try engine.makeRenderState()
            state.update(honoringRenderHold: false)
            let rows = state.rows()
            for sample in samples {
                let prefix = "\(sample.name) col="
                let index = try #require(rows.firstIndex { $0.text.hasPrefix(prefix) }, "\(sample.name): no report")
                let column = try #require(
                    Int(rows[index].text.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)))
                // After the `|` the cursor is one cell further; columns are 1-based.
                let expected = column - 2
                let actual = rows[index - 1].cells.firstIndex { $0.text == "|" }
                if sample.name == "flag" {
                    print("flag under Mosh: server cell \(expected), engine cell \(actual ?? -1)")
                } else {
                    #expect(actual == expected, "\(sample.name)")
                }
            }
        } catch {
            runtime.close()
            await Self.killServers(tag)
            throw error
        }
        await Self.closeAndWait(runtime, tag: tag)
    }
}
