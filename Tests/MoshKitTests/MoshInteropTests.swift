import Foundation
import Testing
import Transport

@testable import MoshKit

/// Interop tests against stock mosh-server 1.4.0 in the test container (docker/README.md).
///
/// Enabled with `MOSHAMMER_INTEROP=1`. Start the server first:
/// `podman-compose -f docker/compose.yml up -d` (or `docker compose …`).
///
/// Each test starts its own `mosh-server` (through the SSH bootstrap) and ends it. The tests
/// that shape traffic with `tc netem` need root inside the container (`podman exec` or
/// `docker exec`, see `MoshInterop.containerExec`) and are skipped without it; the same
/// behaviour is covered without privileges through `LossyRelay`.
@Suite(.enabled(if: MoshInterop.enabled), .serialized, .timeLimit(.minutes(3)))
struct MoshInteropTests {
    /// Connects a new session, runs `body`, and makes sure the server is gone afterwards.
    func withSession(
        cols: Int = 80,
        rows: Int = 24,
        startup: MoshStartupCommand? = nil,
        options: MoshOptions = MoshOptions(),
        _ body: (MoshTransport, MoshRecorder) async throws -> Void
    ) async throws {
        let transport = try MoshInterop.transport(cols: cols, rows: rows, startup: startup, options: options)
        let recorder = MoshRecorder(transport, cols: cols, rows: rows)
        do {
            try await transport.connect()
            try await body(transport, recorder)
        } catch {
            await transport.close()
            await MoshInterop.killAllServers()
            throw error
        }
        await transport.close()
        await MoshInterop.killAllServers()
    }

    func type(_ text: String, into transport: MoshTransport) async throws {
        try await transport.write(Data(text.utf8))
    }

    // MARK: Basics

    @Test func connectsAndReceivesTheInitialScreen() async throws {
        try await self.withSession { transport, recorder in
            #expect(transport.currentState == .connected)
            #expect(await recorder.waitForPrompt())
            #expect(recorder.lines.contains { $0.contains("tester@moshammer-test") })
            #expect(recorder.states == [.connecting, .authenticating, .connected])
            #expect(await recorder.wait { $0.links == [.inContact] })
            #expect(transport.failure == nil)
            // The screen model understood everything the server sent.
            #expect(recorder.screen.unhandled.isEmpty, "\(recorder.screen.unhandled)")
        }
    }

    @Test func typedCommandProducesOutput() async throws {
        try await self.withSession { transport, recorder in
            #expect(await recorder.waitForPrompt())
            // The shell computes the marker, so seeing it proves a round trip (not an echo).
            try await self.type("echo hello-$((6*7))-marker\r", into: transport)
            #expect(await recorder.waitForScreen("hello-42-marker"))
            #expect(recorder.raw.contains("hello-42-marker"))
            // Keystrokes one at a time, as a keyboard sends them.
            for character in "echo k$((1+1))y\r" {
                try await self.type(String(character), into: transport)
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(await recorder.waitForScreen("k2y"))
        }
    }

    @Test func resizeReachesTheRemoteTerminal() async throws {
        try await self.withSession { transport, recorder in
            #expect(await recorder.waitForPrompt())
            try await self.type("stty size\r", into: transport)
            #expect(await recorder.waitForScreen("24 80"))

            recorder.resizeScreen(cols: 100, rows: 30)
            try await transport.resize(cols: 100, rows: 30)
            try await self.type("stty size\r", into: transport)
            #expect(await recorder.waitForScreen("30 100"))
            // The repaint after the size change brought the earlier output along.
            #expect(recorder.lines.contains { $0.contains("24 80") })

            recorder.resizeScreen(cols: 61, rows: 17)
            try await transport.resize(cols: 61, rows: 17)
            try await self.type("stty size\r", into: transport)
            #expect(await recorder.waitForScreen("17 61"))
        }
    }

    @Test func unicodeRoundTrip() async throws {
        try await self.withSession { transport, recorder in
            #expect(await recorder.waitForPrompt())
            // Typed UTF-8 goes to the shell unchanged; printf proves the server-to-client path.
            try await self.type("echo \"grüße-€-日本語-$((2+3))\"\r", into: transport)
            #expect(await recorder.waitForScreen("grüße-€-"))
            #expect(await recorder.wait { $0.raw.contains("grüße-€-日本語-5") })
            try await self.type("printf '\\303\\244\\342\\202\\254-%s\\n' done\r", into: transport)
            #expect(await recorder.waitForScreen("ä€-done"))
        }
    }

    @Test func largeOutputConvergesToTheFinalScreen() async throws {
        try await self.withSession { transport, recorder in
            #expect(await recorder.waitForPrompt())
            try await self.type("seq 1 20000\r", into: transport)
            #expect(await recorder.waitForScreen("20000", timeout: .seconds(20)))
            #expect(await recorder.waitForPrompt())
            // The last 23 numbers and the prompt, nothing else: intermediate output was skipped
            // or overwritten, the final screen is exact.
            let lines = recorder.lines
            #expect(Array(lines.prefix(23)) == (19978...20000).map(String.init), "\(lines)")
            #expect(lines[23].hasSuffix("$"))
            // Far less than the 108,894 bytes the command printed crossed the network as screen updates.
            #expect(recorder.byteCount < 60_000)

            // A wide screen full of text: a multi-fragment repaint.
            recorder.resizeScreen(cols: 200, rows: 60)
            try await transport.resize(cols: 200, rows: 60)
            try await self.type("clear; head -c 9000 /dev/urandom | base64 -w 199; echo end-$((5*5))\r", into: transport)
            #expect(await recorder.waitForScreen("end-25", timeout: .seconds(20)))
            #expect(recorder.lines.filter { $0.count == 199 }.count > 40)
        }
    }

    @Test func idleSessionStaysAliveBeyondTheHeartbeatInterval() async throws {
        try await self.withSession { transport, recorder in
            #expect(await recorder.waitForPrompt())
            try await Task.sleep(for: .seconds(8))
            #expect(transport.currentState == .connected)
            #expect(recorder.links == [.inContact])
            let silence = try #require(await transport.timeSinceLastContact())
            #expect(silence < .seconds(4))
            try await self.type("echo still-$((1+2))\r", into: transport)
            #expect(await recorder.waitForScreen("still-3"))
        }
    }

    @Test func startupCommandRunsInsteadOfTheShell() async throws {
        let transport = try MoshInterop.transport(startup: .shell("echo started-$((6*7)) \"$0\"; sleep 1"))
        let recorder = MoshRecorder(transport)
        try await transport.connect()
        #expect(await recorder.waitForScreen("started-42"))
        // The command ends, so the server ends the session.
        #expect(await recorder.wait { $0.states.last == .disconnected(.remoteClosed(exitStatus: nil)) })
        await transport.close()

        let direct = try MoshInterop.transport(startup: .argv(["sh", "-c", "echo \"argv-$1-$2\"; sleep 1", "sh", "a b", "c'd"]))
        let directRecorder = MoshRecorder(direct)
        try await direct.connect()
        #expect(await directRecorder.waitForScreen("argv-a b-c'd"))
        #expect(await directRecorder.wait { $0.states.last?.isTerminal == true })
        #expect(try await MoshInterop.waitForServerCount { $0 == 0 } == 0)
    }

    // MARK: Shutdown and failures

    @Test func cleanShutdownMakesTheServerExit() async throws {
        await MoshInterop.killAllServers()
        #expect(try await MoshInterop.waitForServerCount { $0 == 0 } == 0)
        let transport = try MoshInterop.transport()
        let recorder = MoshRecorder(transport)
        try await transport.connect()
        #expect(await recorder.waitForPrompt())
        #expect(try await MoshInterop.serverCount() == 1)

        let start = ContinuousClock.now
        await transport.close()
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(transport.currentState == .disconnected(.closedByUser))
        #expect(await recorder.wait { $0.states.last == .disconnected(.closedByUser) })
        #expect(try await MoshInterop.waitForServerCount { $0 == 0 } == 0)
        // Closing again is harmless; using it afterwards fails cleanly.
        await transport.close()
        await #expect(throws: TransportError.notConnected) { try await transport.write(Data("x".utf8)) }
        await #expect(throws: TransportError.alreadyStarted) { try await transport.connect() }
    }

    @Test func remoteExitEndsTheSession() async throws {
        let transport = try MoshInterop.transport()
        let recorder = MoshRecorder(transport)
        try await transport.connect()
        #expect(await recorder.waitForPrompt())
        try await self.type("exit\r", into: transport)
        #expect(await recorder.wait { $0.states.last == .disconnected(.remoteClosed(exitStatus: nil)) })
        #expect(try await MoshInterop.waitForServerCount { $0 == 0 } == 0)
        await transport.close()
    }

    @Test func killedServerIsReported() async throws {
        let options = MoshOptions(noContactThreshold: .seconds(2), silenceTimeout: .seconds(7))
        let transport = try MoshInterop.transport(options: options)
        let recorder = MoshRecorder(transport)
        try await transport.connect()
        #expect(await recorder.waitForPrompt())
        await MoshInterop.killAllServers(signal: "KILL")
        let killedAt = ContinuousClock.now

        // Either the host answers "port unreachable" (direct network path), or there is only
        // silence (through a port forwarder): first "no contact", then the silence timeout.
        #expect(await recorder.wait(timeout: .seconds(6)) { $0.links.contains(.noContact) || $0.states.last?.isTerminal == true })
        #expect(await recorder.wait(timeout: .seconds(12)) { $0.states.last?.isTerminal == true })
        #expect(ContinuousClock.now - killedAt < .seconds(12))
        let failure = try #require(transport.failure)
        #expect(failure == .serverGone || failure == .silenceTimeout)
        switch recorder.states.last {
        case .disconnected(.keepaliveTimeout), .disconnected(.connectionLost): break
        default: Issue.record("unexpected final state \(String(describing: recorder.states.last))")
        }
        await transport.close()
    }

    @Test func unreachableUDPPortFailsWithATypedErrorInBoundedTime() async throws {
        await MoshInterop.killAllServers()
        _ = try await MoshInterop.waitForServerCount { $0 == 0 }
        // A port of the mapped range with nothing behind it, and a key no server has.
        let endpoint = MoshEndpoint(host: MoshInterop.host, port: MoshInterop.moshPorts.upperBound, key: Data(repeating: 7, count: 16))
        let transport = MoshTransport(endpoint: endpoint, options: MoshOptions(udpConnectTimeout: .seconds(3)))
        let recorder = MoshRecorder(transport)
        let start = ContinuousClock.now
        await #expect(throws: TransportError.self) { try await transport.connect() }
        let elapsed = ContinuousClock.now - start
        #expect(elapsed < .seconds(5))
        let failure = try #require(transport.failure)
        guard case .udpUnreachable(let reason) = failure else {
            Issue.record("unexpected failure \(failure)")
            return
        }
        #expect(reason == .noResponse(afterSeconds: 3) || reason == .portUnreachable)
        #expect(failure.suggestsSSHFallback)
        #expect(await recorder.wait { $0.states.last == .failed(failure.transportError) })
        #expect(recorder.states.first == .connecting)
        await transport.close()
    }

    @Test func droppedUDPFailsWithNoResponse() async throws {
        // A firewall that silently drops UDP: the server runs, but nothing gets through.
        let (endpoint, _) = try await MoshInterop.startServer()
        let relay = try await LossyRelay(
            serverHost: endpoint.host, serverPort: endpoint.port,
            settings: .init(loss: 0, delay: .milliseconds(0), blackhole: true))
        let transport = MoshTransport(
            endpoint: MoshEndpoint(host: "127.0.0.1", port: relay.port, key: endpoint.key),
            options: MoshOptions(udpConnectTimeout: .seconds(2)))
        let start = ContinuousClock.now
        await #expect(throws: TransportError.hostUnreachable(detail: "no answer on the Mosh UDP port")) {
            try await transport.connect()
        }
        #expect(ContinuousClock.now - start < .seconds(4))
        #expect(transport.failure == .udpUnreachable(.noResponse(afterSeconds: 2)))
        #expect(relay.counters.dropped >= 2)  // it retried
        await relay.close()

        // A wrong key looks the same: the server ignores what it cannot authenticate.
        let wrongKey = MoshTransport(
            endpoint: MoshEndpoint(host: endpoint.host, port: endpoint.port, key: Data(repeating: 1, count: 16)),
            options: MoshOptions(udpConnectTimeout: .seconds(2)))
        await #expect(throws: TransportError.self) { try await wrongKey.connect() }
        if case .udpUnreachable = wrongKey.failure {} else { Issue.record("unexpected \(String(describing: wrongKey.failure))") }
        await MoshInterop.killAllServers()
    }

    @Test func bootstrapFailuresAreTyped() async throws {
        var server = MoshInterop.serverConfig()
        server.command = "mosh-server-that-does-not-exist"
        let missing = MoshTransport(ssh: try MoshInterop.sshConfig(), server: server, hostKeyVerifier: MoshInterop.verifier())
        let recorder = MoshRecorder(missing)
        await #expect(throws: TransportError.channelRequestRefused(request: "mosh-server")) { try await missing.connect() }
        #expect(missing.failure == .serverNotInstalled)
        #expect(missing.failure?.suggestsSSHFallback == true)
        #expect(await recorder.wait { $0.states == [.connecting, .authenticating, .failed(.channelRequestRefused(request: "mosh-server"))] })

        // A port range mosh-server may not bind.
        server = MoshInterop.serverConfig()
        server.portRange = 22...23
        let noPort = MoshTransport(ssh: try MoshInterop.sshConfig(), server: server, hostKeyVerifier: MoshInterop.verifier())
        await #expect(throws: TransportError.self) { try await noPort.connect() }
        // Rootless podman refuses the bind (serverPortUnavailable). Docker allows
        // unprivileged users to bind low ports inside the container, so there the
        // server starts on a port that is not forwarded and UDP gets no answer.
        switch noPort.failure {
        case .serverPortUnavailable?, .udpUnreachable?: break
        default: Issue.record("unexpected \(String(describing: noPort.failure))")
        }
        await MoshInterop.killAllServers()

        // SSH itself failing is reported as such, and does not suggest a fallback to SSH.
        var ssh = try MoshInterop.sshConfig()
        ssh.port = 1
        ssh.connectTimeout = .seconds(3)
        let noSSH = MoshTransport(ssh: ssh, server: MoshInterop.serverConfig(), hostKeyVerifier: MoshInterop.verifier())
        await #expect(throws: TransportError.connectionRefused) { try await noSSH.connect() }
        #expect(noSSH.failure == .ssh(.connectionRefused))
        #expect(noSSH.failure?.suggestsSSHFallback == false)
        #expect(try await MoshInterop.serverCount() == 0)
    }

    @Test func localeFallbackFindsAUsableLocale() async throws {
        // No UTF-8 locale at all (the remote environment says C, the requested one does not
        // exist): the real error text maps to the typed error that triggers the next locale.
        let first = try await MoshInterop.remote("LANG=C LC_ALL=C mosh-server new -s -p \(MoshInterop.moshPorts.lowerBound):\(MoshInterop.moshPorts.upperBound) -l LANG=xx_YY.UTF-8")
        #expect(throws: MoshError.serverLocaleNotUTF8) {
            try MoshBootstrap.parse(stdout: first.stdout, stderr: first.stderr, exitStatus: first.exitStatus)
        }
        // And the whole path with a missing first locale on a host whose own locale is UTF-8.
        let transport = MoshTransport(
            ssh: try MoshInterop.sshConfig(),
            server: MoshServerConfig(locales: ["xx_YY.UTF-8", "C.UTF-8"], portRange: MoshInterop.moshPorts),
            hostKeyVerifier: MoshInterop.verifier())
        let recorder = MoshRecorder(transport)
        try await transport.connect()
        #expect(await recorder.waitForPrompt())
        await transport.close()
        await MoshInterop.killAllServers()
    }

    // MARK: Loss and delay

    @Test func convergesThroughALossyDelayedRelay() async throws {
        let (endpoint, _) = try await MoshInterop.startServer()
        // 20 % loss and 50 ms delay in each direction (36 % round-trip loss, 100 ms RTT).
        let relay = try await LossyRelay(
            serverHost: endpoint.host, serverPort: endpoint.port, settings: .init(loss: 0.2, delay: .milliseconds(50)))
        let transport = MoshTransport(endpoint: MoshEndpoint(host: "127.0.0.1", port: relay.port, key: endpoint.key))
        let recorder = MoshRecorder(transport)
        try await transport.connect()
        #expect(await recorder.waitForPrompt(timeout: .seconds(20)))
        for index in 1...8 {
            try await self.type("echo lossy-\(index)-$((\(index)*\(index)))\r", into: transport)
            #expect(await recorder.waitForScreen("lossy-\(index)-\(index * index)", timeout: .seconds(20)), "command \(index)")
        }
        try await self.type("seq 1 3000; echo fin-$((9*9))\r", into: transport)
        #expect(await recorder.waitForScreen("fin-81", timeout: .seconds(30)))
        #expect(await recorder.waitForPrompt(timeout: .seconds(20)))
        // Every command ran exactly once, in order: the screen ends with the last numbers.
        let lines = recorder.lines
        let finIndex = try #require(lines.firstIndex { $0 == "fin-81" })
        #expect(Array(lines[(finIndex - 5)..<finIndex]) == (2996...3000).map(String.init), "\(lines)")
        #expect(relay.counters.dropped >= 3, "\(relay.counters)")
        #expect(transport.currentState == .connected)
        await transport.close()
        await relay.close()
        await MoshInterop.killAllServers()
    }

    @Test(.enabled(if: MoshInterop.enabled && MoshInterop.containerExec != nil, "needs podman/docker exec for tc netem"))
    func convergesUnderNetemLossAndDelay() async throws {
        try MoshInterop.setNetem(nil)
        do {
            try await self.withSession { transport, recorder in
                #expect(await recorder.waitForPrompt())
                try MoshInterop.setNetem("loss 20% delay 100ms")
                for index in 1...6 {
                    try await self.type("echo netem-\(index)-$((\(index)+100))\r", into: transport)
                    #expect(await recorder.waitForScreen("netem-\(index)-\(index + 100)", timeout: .seconds(30)), "command \(index)")
                }
                try await self.type("seq 1 2000; echo fin-$((8*8))\r", into: transport)
                #expect(await recorder.waitForScreen("fin-64", timeout: .seconds(40)))
                #expect(await recorder.waitForPrompt(timeout: .seconds(30)))
                let lines = recorder.lines
                let finIndex = try #require(lines.firstIndex { $0 == "fin-64" })
                #expect(Array(lines[(finIndex - 5)..<finIndex]) == (1996...2000).map(String.init), "\(lines)")
                #expect(transport.currentState == .connected)
                try MoshInterop.setNetem(nil)
            }
        } catch {
            try? MoshInterop.setNetem(nil)
            throw error
        }
        try MoshInterop.setNetem(nil)
    }

    // MARK: Roaming

    @Test func roamingKeepsTheSessionAcrossRebinds() async throws {
        try await self.withSession { transport, recorder in
            #expect(await recorder.waitForPrompt())
            try await self.type("echo before-$((1+1))\r", into: transport)
            #expect(await recorder.waitForScreen("before-2"))

            for round in 1...3 {
                // A new socket: the server sees a new source port from now on.
                await transport.rebind()
                try await self.type("echo roamed-\(round)-$((\(round)*11))\r", into: transport)
                #expect(await recorder.waitForScreen("roamed-\(round)-\(round * 11)"), "round \(round)")
            }
            // Input typed right before a rebind is not lost, output produced meanwhile arrives.
            try await self.type("sleep 0.5; echo late-$((3*3))\r", into: transport)
            await transport.rebind()
            await transport.rebind()
            #expect(await recorder.waitForScreen("late-9"))
            #expect(transport.currentState == .connected)
            #expect(recorder.links == [.inContact])
            #expect(try await MoshInterop.serverCount() == 1)
        }
    }

    // MARK: Resume

    @Test func resumeFromASnapshotContinuesTheSessionAndRepaints() async throws {
        await MoshInterop.killAllServers()
        var transport: MoshTransport? = try MoshInterop.transport()
        var recorder: MoshRecorder? = MoshRecorder(transport!)
        try await transport!.connect()
        #expect(await recorder!.waitForPrompt())
        try await self.type("export KEEP=kept-$((20+3)); echo first-$((4*4))\r", into: transport!)
        #expect(await recorder!.waitForScreen("first-16"))
        #expect(await recorder!.waitForPrompt())
        let screenBefore = recorder!.lines

        let snapshot = try #require(await transport!.snapshot())
        #expect(snapshot.host == "127.0.0.1")
        #expect(MoshInterop.moshPorts.contains(snapshot.port))
        // It survives the Keychain: encode and decode.
        let stored = try JSONEncoder().encode(snapshot)
        let restored = try JSONDecoder().decode(MoshSessionSnapshot.self, from: stored)

        // The process "dies": the transport is dropped without a shutdown.
        transport = nil
        recorder = nil
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await MoshInterop.serverCount() == 1)

        let resumed = MoshTransport.resume(from: restored, cols: 80, rows: 24)
        let resumedRecorder = MoshRecorder(resumed)
        try await resumed.connect()
        // The whole screen comes back, exactly as it was.
        #expect(await resumedRecorder.wait(timeout: .seconds(10)) { $0.lines == screenBefore }, "\(resumedRecorder.lines)")
        // And the session is the same one: the shell still knows the variable.
        try await self.type("echo $KEEP-again\r", into: resumed)
        #expect(await resumedRecorder.waitForScreen("kept-23-again"))
        #expect(resumedRecorder.lines.contains { $0.contains("first-16") })
        #expect(try await MoshInterop.serverCount() == 1)
        #expect(resumedRecorder.screen.unhandled.isEmpty, "\(resumedRecorder.screen.unhandled)")

        await resumed.close()
        #expect(try await MoshInterop.waitForServerCount { $0 == 0 } == 0)
    }

    @Test func resumeFromAStaleSnapshotAndWithAnotherSize() async throws {
        await MoshInterop.killAllServers()
        let transport = try MoshInterop.transport()
        let recorder = MoshRecorder(transport)
        try await transport.connect()
        #expect(await recorder.waitForPrompt())
        // The snapshot is taken early…
        let stale = try #require(await transport.snapshot())
        // …and the session goes on for a while, so that both state numbers and the sequence
        // number in the snapshot are long out of date.
        for index in 1...12 {
            try await self.type("echo round-\(index)-$((\(index)*3))\r", into: transport)
            #expect(await recorder.waitForScreen("round-\(index)-\(index * 3)"))
        }
        try await self.type("clear; echo kept-on-screen-$((7*7))\r", into: transport)
        #expect(await recorder.waitForScreen("kept-on-screen-49"))
        // Stop without telling the server.
        let fresh = await transport.detach()
        #expect(fresh != nil)
        #expect(await recorder.wait { $0.states.last == .disconnected(.closedByUser) })
        #expect(try await MoshInterop.serverCount() == 1)

        // Resume from the stale snapshot with a different terminal size.
        let resumed = MoshTransport.resume(from: stale, cols: 100, rows: 30)
        let resumedRecorder = MoshRecorder(resumed, cols: 100, rows: 30)
        try await resumed.connect()
        #expect(await resumedRecorder.waitForScreen("kept-on-screen-49", timeout: .seconds(12)))
        try await self.type("stty size; echo stale-$((2+3))\r", into: resumed)
        #expect(await resumedRecorder.waitForScreen("stale-5"))
        #expect(resumedRecorder.lines.contains("30 100"))
        // Typed input arrived once: one line with the result.
        #expect(resumedRecorder.lines.filter { $0 == "stale-5" }.count == 1)

        // A second resume from the same stale snapshot (the first one is dropped mid-air).
        _ = await resumed.detach()
        let again = MoshTransport.resume(from: stale, cols: 80, rows: 24)
        let againRecorder = MoshRecorder(again)
        try await again.connect()
        #expect(await againRecorder.waitForScreen("stale-5", timeout: .seconds(12)))
        try await self.type("echo third-$((6+6))\r", into: again)
        #expect(await againRecorder.waitForScreen("third-12"))
        #expect(try await MoshInterop.serverCount() == 1)
        await again.close()
        #expect(try await MoshInterop.waitForServerCount { $0 == 0 } == 0)
    }

    @Test func resumeFailsWithATypedErrorWhenTheServerIsGone() async throws {
        let transport = try MoshInterop.transport()
        let recorder = MoshRecorder(transport)
        try await transport.connect()
        #expect(await recorder.waitForPrompt())
        let snapshot = try #require(await transport.detach())
        await MoshInterop.killAllServers(signal: "KILL")
        _ = try await MoshInterop.waitForServerCount { $0 == 0 }

        let resumed = MoshTransport.resume(from: snapshot, cols: 80, rows: 24, options: MoshOptions(udpConnectTimeout: .seconds(2)))
        let start = ContinuousClock.now
        await #expect(throws: TransportError.self) { try await resumed.connect() }
        #expect(ContinuousClock.now - start < .seconds(4))
        if case .udpUnreachable = resumed.failure {} else { Issue.record("unexpected \(String(describing: resumed.failure))") }

        var broken = snapshot
        broken.host = "not an address"
        let invalid = MoshTransport.resume(from: broken, cols: 80, rows: 24)
        await #expect(throws: TransportError.self) { try await invalid.connect() }
        #expect(invalid.failure == .invalidSnapshot)
    }

    // MARK: Ground truth

    /// The stock client, as a black box, against a server started by our bootstrap: the port
    /// and key we parse are what a real client needs, and the server we talk to in the other
    /// tests behaves for it as it does for us. The client needs a terminal, so a few lines of
    /// Python give it a pty; only "FOUND" or "MISSING" comes back (never the key).
    @Test(.enabled(if: MoshInterop.enabled && FileManager.default.isExecutableFile(atPath: "/usr/bin/mosh-client")
        && FileManager.default.isExecutableFile(atPath: "/usr/bin/python3"), "needs stock mosh-client and python3"))
    func stockClientAcceptsOurBootstrap() async throws {
        await MoshInterop.killAllServers()
        let (endpoint, _) = try await MoshInterop.startServer()
        let key = endpoint.key.base64EncodedString().replacingOccurrences(of: "=", with: "")
        #expect(key.count == 22)
        let script = """
            import fcntl, os, pty, select, struct, sys, termios, time
            pid, fd = pty.fork()
            if pid == 0:
                os.execv("/usr/bin/mosh-client", ["mosh-client", sys.argv[1], sys.argv[2]])
            fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
            out = b""; start = time.time(); sent = False; done = False
            while time.time() - start < 12:
                ready, _, _ = select.select([fd], [], [], 0.1)
                if ready:
                    try:
                        data = os.read(fd, 65536)
                    except OSError:
                        break
                    if not data:
                        break
                    out += data
                if not sent and time.time() - start > 1:
                    os.write(fd, b"echo stock-$((3*3))-ok\\r"); sent = True
                if b"stock-9-ok" in out and not done:
                    os.write(fd, b"exit\\r"); done = True
            print("FOUND" if b"stock-9-ok" in out else "MISSING", len(out), round(time.time() - start, 1))
            """
        var environment = ProcessInfo.processInfo.environment
        environment["MOSH_KEY"] = key
        environment["TERM"] = "xterm-256color"
        environment["LANG"] = "C.UTF-8"
        environment["LC_ALL"] = "C.UTF-8"
        environment["MOSH_PREDICTION_DISPLAY"] = "never"
        let arguments = ["/usr/bin/python3", "-I", "-c", script, endpoint.host, String(endpoint.port)]
        let result = try await Task.detached { try MoshInterop.run(arguments, environment: environment) }.value
        #expect(result.output.contains("FOUND"), "\(result)")
        // The stock client's "exit" ended the session the stock way.
        #expect(try await MoshInterop.waitForServerCount { $0 == 0 } == 0)
        await MoshInterop.killAllServers()
    }
}
