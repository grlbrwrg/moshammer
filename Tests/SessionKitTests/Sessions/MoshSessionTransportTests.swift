import Foundation
import MoshKit
import Testing
import Transport

@testable import SessionKit

/// `MoshSessionTransport` with scripted legs: resume, bootstrap, SSH fallback, and the
/// snapshot it keeps for the next process.
@Suite struct MoshSessionTransportTests {
    private func transport(
        _ script: LegScript, store: MoshSnapshotStore? = nil, key: String? = "s1", resumes: Bool = true,
        interval: Duration = .milliseconds(20)
    ) -> MoshSessionTransport {
        MoshSessionTransport(
            legs: script.legs, resumesRemoteSession: resumes, snapshots: store, snapshotKey: key,
            snapshotInterval: interval)
    }

    /// Leaves a snapshot under `key`, as a process that died would have.
    private func leaveSnapshot(in store: MoshSnapshotStore, key: String = "s1", port: Int = 60500) async {
        let lease = await store.takeOver(key)
        await store.save(MoshSnapshotStoreTests.snapshot(port: port), for: lease)
        await store.release(lease, delete: false)
    }

    /// Waits for exactly these link events; says what came instead.
    private func expectLinks(
        _ recorder: SessionTransportRecorder, _ expected: [SessionLinkEvent],
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while recorder.links.values != expected, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(recorder.links.values == expected, sourceLocation: sourceLocation)
    }

    // MARK: Bootstrap and fallback

    @Test func aNewSessionBootstrapsAndStoresItsSnapshotBeforeItIsConnected() async throws {
        let script = LegScript()
        let store = makeSnapshotStore()
        let transport = transport(script, store: store)
        let recorder = SessionTransportRecorder(transport)
        #expect(!transport.isRoaming)
        try await transport.connect()

        #expect(transport.isRoaming)
        #expect(!transport.continuedRemoteSession)
        #expect(transport.fallback == nil)
        #expect(script.bootstraps.count == 1 && script.resumes.isEmpty)
        // `connect()` returned: the snapshot is there already.
        #expect(await store.hasSnapshot("s1"))
        try await eventually { recorder.states.values == [.connecting, .authenticating, .connected] }
        try await expectLinks(recorder, [.inContact])

        try await transport.write(Data("ls\n".utf8))
        #expect(script.bootstraps[0].written == Array("ls\n".utf8))
        script.bootstraps[0].emit("hello")
        // Mosh output starts with "grapheme clustering off" (the server counts per code point).
        try await eventually { recorder.text == "\u{1b}[?2027lhello" }
        script.bootstraps[0].emit(" again")
        try await eventually { recorder.text == "\u{1b}[?2027lhello again" }
        #expect(await transport.probeLiveness(timeout: .seconds(1)), "silence is not death over Mosh")
        await transport.close()
    }

    @Test func udpBlockedFallsBackToSSHAndSaysWhy() async throws {
        let script = LegScript(bootstrapFailures: [.udpUnreachable(.noResponse(afterSeconds: 8))])
        let store = makeSnapshotStore()
        let transport = transport(script, store: store)
        let recorder = SessionTransportRecorder(transport)
        try await transport.connect()

        #expect(transport.currentState == .connected)
        #expect(!transport.isRoaming, "the fallback is probed and reconnected like SSH")
        #expect(transport.fallback?.notice == "Mosh unreachable (UDP blocked?) — using SSH")
        #expect(script.fallbacks.count == 1)
        #expect(await !store.hasSnapshot("s1"), "nothing to resume over SSH")
        // One attempt for the UI: no failed state in between.
        try await eventually { recorder.states.values.last == .connected }
        #expect(!recorder.states.values.contains { $0.isTerminal })

        // Input and output go through the SSH connection, and so does the liveness probe.
        try await transport.write(Data("x".utf8))
        #expect(script.fallbacks[0].written == Array("x".utf8))
        script.fallbacks[0].emit("over ssh")
        // No preamble over SSH: the engine keeps clustering graphemes.
        try await eventually { recorder.text == "over ssh" }
        #expect(await transport.probeLiveness(timeout: .seconds(1)))
        #expect(script.fallbacks[0].probeCalls == 1)
        script.fallbacks[0].setAnswersProbes(false)
        #expect(await !transport.probeLiveness(timeout: .seconds(1)))

        // Its loss is an ordinary lost connection, not the end of a remote session.
        script.fallbacks[0].drop(.connectionLost(detail: nil))
        try await eventually { recorder.states.values.last == .disconnected(.connectionLost(detail: nil)) }
        #expect(transport.remoteEnd == nil)
        try await eventually { recorder.outputFinished }
    }

    @Test func everyMoshOnlyFailureFallsBackWithItsOwnReason() async throws {
        for error in [MoshError.serverNotInstalled, .serverLocaleNotUTF8, .udpUnreachable(.portUnreachable)] {
            let script = LegScript(bootstrapFailures: [error])
            let transport = transport(script)
            try await transport.connect()
            #expect(transport.fallback == MoshSessionPolicy.fallback(for: error))
            await transport.close()
        }
    }

    @Test func authenticationAndHostKeyFailuresNeverFallBack() async throws {
        let host = SSHHostKey(keyType: "ssh-ed25519", blob: Data([1, 2, 3]))
        let mismatch = HostKeyMismatch(host: "h", port: 22, presented: host, knownFingerprints: ["SHA256:x"])
        let failures: [TransportError] = [
            .authenticationFailed, .hostKeyMismatch(mismatch), .hostKeyUnknown(host), .hostKeyRejected(host),
            .connectionRefused,
        ]
        for failure in failures {
            let script = LegScript(bootstrapFailures: [.ssh(failure)])
            let transport = transport(script)
            let recorder = SessionTransportRecorder(transport)
            await #expect(throws: failure) { try await transport.connect() }
            #expect(script.fallbacks.isEmpty, "\(failure)")
            #expect(transport.fallback == nil)
            try await eventually { recorder.states.values.last == .failed(failure) }
            try await eventually { recorder.outputFinished }
        }
    }

    @Test func aFailedFallbackFailsTheAttemptWithTheSSHError() async throws {
        let script = LegScript(bootstrapFailures: [.serverNotInstalled], fallbackFailure: .connectionRefused)
        let transport = transport(script)
        await #expect(throws: TransportError.connectionRefused) { try await transport.connect() }
        #expect(transport.currentState == .failed(.connectionRefused))
    }

    @Test func withoutAFallbackTheMoshErrorIsReported() async throws {
        let script = LegScript(bootstrapFailures: [.serverNotInstalled], allowsFallback: false)
        let transport = transport(script)
        await #expect(throws: MoshError.serverNotInstalled.transportError) { try await transport.connect() }
    }

    // MARK: Resume

    @Test func aStoredSnapshotIsResumedAndReplacedByAFreshOne() async throws {
        let script = LegScript()
        let store = makeSnapshotStore()
        await leaveSnapshot(in: store, port: 60500)
        let transport = transport(script, store: store, interval: .seconds(60))
        try await transport.connect()

        #expect(script.resumes.count == 1 && script.bootstraps.isEmpty)
        #expect(script.resumedFrom.first?.port == 60500)
        #expect(transport.isRoaming && transport.continuedRemoteSession)
        // A fresh snapshot was stored before `.connected`: its floor is the resumed leg's.
        #expect(script.resumes[0].snapshotCalls == 1)
        // While this transport lives, nobody else can resume the session.
        #expect(await store.claim("s1") == nil)
        let second = self.transport(LegScript(), store: store)
        try await second.connect()
        #expect(!second.continuedRemoteSession, "a second transport bootstraps instead of resuming twice")
        await second.close()
        await transport.close()
    }

    /// The profile's `mosh.prediction`, changed while the session is open: the connected
    /// leg is told, and so is every leg this transport makes afterwards.
    @Test func thePredictionSettingReachesTheConnectedLegAndLaterOnes() async throws {
        let script = LegScript()
        let transport = transport(script, store: nil, key: nil)
        try await transport.connect()
        #expect(script.bootstraps[0].predictions.isEmpty)
        await transport.setPrediction(.never)
        await transport.setPrediction(.always)
        #expect(script.bootstraps[0].predictions == [.never, .always])
        await transport.close()

        // Set before the connection exists: the leg hears it before it connects.
        let later = LegScript()
        let second = self.transport(later, store: nil, key: nil)
        await second.setPrediction(.never)
        try await second.connect()
        #expect(later.bootstraps[0].predictions == [.never])
        await second.close()
    }

    @Test func aGoneServerMeansANewSessionForAZellijProfile() async throws {
        let script = LegScript(resumeFailures: [.udpUnreachable(.portUnreachable)])
        let store = makeSnapshotStore()
        await leaveSnapshot(in: store, port: 60500)
        let transport = transport(script, store: store)
        try await transport.connect()

        #expect(script.resumes.count == 1 && script.bootstraps.count == 1)
        #expect(transport.isRoaming && !transport.continuedRemoteSession)
        #expect(transport.remoteEnd == nil)
        // The stored snapshot is the new session's.
        #expect(await store.peek("s1")?.port == script.bootstraps[0].port)
        await transport.close()
    }

    @Test func aSilentResumeKeepsTheSnapshotWhileTheHostCannotBeReached() async throws {
        // Zellij profile: the bootstrap fails too (no network).
        let script = LegScript(
            bootstrapFailures: [.ssh(.hostUnreachable(detail: nil))],
            resumeFailures: [.udpUnreachable(.noResponse(afterSeconds: 8))])
        let store = makeSnapshotStore()
        await leaveSnapshot(in: store)
        let transport = transport(script, store: store)
        await #expect(throws: TransportError.hostUnreachable(detail: nil)) { try await transport.connect() }
        #expect(transport.remoteEnd == nil)
        #expect(await store.hasSnapshot("s1"))
        // The next attempt resumes again.
        let next = self.transport(LegScript(), store: store)
        try await next.connect()
        #expect(next.continuedRemoteSession)
        await next.close()
    }

    @Test func aSilentResumeIsGivenUpOnceSSHShowsTheHostIsThere() async throws {
        // SSH works, UDP does not: a new session over the fallback, the old snapshot is dropped.
        let script = LegScript(
            bootstrapFailures: [.udpUnreachable(.noResponse(afterSeconds: 8))],
            resumeFailures: [.udpUnreachable(.noResponse(afterSeconds: 8))])
        let store = makeSnapshotStore()
        await leaveSnapshot(in: store)
        let transport = transport(script, store: store)
        try await transport.connect()
        #expect(transport.fallback != nil)
        #expect(await !store.hasSnapshot("s1"))
    }

    @Test func aPlainShellWhoseServerIsGoneEndsInsteadOfStartingOver() async throws {
        let script = LegScript(resumeFailures: [.udpUnreachable(.portUnreachable)])
        let store = makeSnapshotStore()
        await leaveSnapshot(in: store)
        let transport = transport(script, store: store, resumes: false)
        await #expect(throws: TransportError.self) { try await transport.connect() }
        #expect(transport.remoteEnd == .serverGone)
        #expect(script.bootstraps.isEmpty, "a new shell is the user's decision")
        #expect(script.hostChecks == 0)
        #expect(await !store.hasSnapshot("s1"))
    }

    @Test func aPlainShellThatDoesNotAnswerIsOnlyGivenUpWhenTheHostIsReachable() async throws {
        let store = makeSnapshotStore()
        await leaveSnapshot(in: store)
        // No network: the shell may well be alive. Keep the snapshot, fail as a network error.
        let offline = LegScript(
            resumeFailures: [.udpUnreachable(.noResponse(afterSeconds: 8))], hostUnreachable: .timeout(.connect))
        let first = transport(offline, store: store, resumes: false)
        await #expect(throws: TransportError.timeout(.connect)) { try await first.connect() }
        #expect(first.remoteEnd == nil)
        #expect(offline.hostChecks == 1)
        #expect(await store.hasSnapshot("s1"))

        // The host answers over SSH but the session does not: it is gone.
        let online = LegScript(resumeFailures: [.udpUnreachable(.noResponse(afterSeconds: 8))])
        let second = transport(online, store: store, resumes: false)
        await #expect(throws: TransportError.self) { try await second.connect() }
        #expect(second.remoteEnd == .serverGone)
        #expect(online.hostChecks == 1 && online.bootstraps.isEmpty)
        #expect(await !store.hasSnapshot("s1"))
    }

    // MARK: Snapshot policy

    @Test func theSnapshotIsRewrittenOnlyWhenTheStateNumbersChanged() async throws {
        let script = LegScript()
        let store = makeSnapshotStore()
        let transport = transport(script, store: store, interval: .milliseconds(15))
        try await transport.connect()
        let leg = script.bootstraps[0]

        func storedHostState() async -> UInt64? { await store.peek("s1")?.hostState }
        #expect(await storedHostState() == 1)
        // Idle: the keeper looks, but writes nothing new.
        try await eventually { leg.snapshotCalls >= 4 }
        #expect(await storedHostState() == 1)
        #expect(await store.peek("s1")?.sequenceFloor == (1 << 40) + 1, "an idle session costs no Keychain writes")

        leg.advance()
        let advanced = ContinuousClock.now
        while await storedHostState() != 2 {
            #expect(ContinuousClock.now - advanced < .seconds(5))
            try await Task.sleep(for: .milliseconds(5))
        }
        await transport.close()
    }

    @Test func goingToTheBackgroundStoresTheSnapshotNow() async throws {
        let script = LegScript()
        let store = makeSnapshotStore()
        let transport = transport(script, store: store, interval: .seconds(60))
        try await transport.connect()
        script.bootstraps[0].advance()
        #expect(await store.peek("s1")?.hostState == 1)
        await transport.prepareForSuspension()
        #expect(await store.peek("s1")?.hostState == 2)
    }

    @Test func closingEndsTheRemoteSessionAndDeletesTheSnapshot() async throws {
        let script = LegScript()
        let store = makeSnapshotStore()
        let transport = transport(script, store: store)
        let recorder = SessionTransportRecorder(transport)
        try await transport.connect()
        await transport.close()
        #expect(script.bootstraps[0].closeCalls == 1)
        try await eventually { recorder.states.values.last == .disconnected(.closedByUser) }
        #expect(transport.remoteEnd == nil)
        try await eventuallyAsync { await !store.hasSnapshot("s1") }
        try await eventually { recorder.outputFinished }
    }

    @Test func aGoneServerIsReportedAsTheEndOfTheRemoteSession() async throws {
        let script = LegScript()
        let store = makeSnapshotStore()
        let transport = transport(script, store: store)
        let recorder = SessionTransportRecorder(transport)
        try await transport.connect()
        script.bootstraps[0].serverGone()
        try await eventually { recorder.states.values.last?.isTerminal == true }
        #expect(transport.remoteEnd == .serverGone)
        #expect(!transport.isRoaming)
        try await eventuallyAsync { await !store.hasSnapshot("s1") }
    }

    @Test func theRemoteProgramEndingIsNotALostConnection() async throws {
        let script = LegScript()
        let store = makeSnapshotStore()
        let transport = transport(script, store: store)
        let recorder = SessionTransportRecorder(transport)
        try await transport.connect()
        script.bootstraps[0].emit("logout")
        script.bootstraps[0].end(.remoteClosed(exitStatus: nil))
        try await eventually { recorder.states.values.last == .disconnected(.remoteClosed(exitStatus: nil)) }
        #expect(transport.remoteEnd == .programEnded)
        // The last output still arrived.
        try await eventually { recorder.outputFinished }
        #expect(recorder.text == "\u{1b}[?2027llogout")
        try await eventuallyAsync { await !store.hasSnapshot("s1") }
    }

    @Test func detachingLeavesTheRemoteSessionAndItsSnapshot() async throws {
        let script = LegScript()
        let store = makeSnapshotStore()
        let transport = transport(script, store: store, interval: .seconds(60))
        let recorder = SessionTransportRecorder(transport)
        try await transport.connect()
        script.bootstraps[0].advance()
        await transport.detach()
        try await eventually { recorder.states.values.last == .disconnected(.closedByUser) }
        #expect(script.bootstraps[0].closeCalls == 0, "the server was not told to shut down")
        #expect(transport.remoteEnd == nil)
        // The newest state is stored, and the key is free for the next transport.
        #expect(await store.peek("s1")?.hostState == 2)
        let next = self.transport(LegScript(), store: store)
        try await eventuallyAsync {
            guard let claim = await store.claim("s1") else { return false }
            await store.release(claim.lease, delete: false)
            return true
        }
        try await next.connect()
        #expect(next.continuedRemoteSession)
        await next.close()
    }

    @Test func aDroppedTransportLeavesTheSnapshotForTheNextProcess() async throws {
        let store = makeSnapshotStore()
        do {
            let transport = transport(LegScript(), store: store)
            try await transport.connect()
        }
        // The "next process": a new store over the same storage would see it; here the
        // lease of the dropped transport is still registered, as it would not be after a
        // real process death, so only the storage is checked.
        #expect(await store.hasSnapshot("s1"))
    }

    // MARK: Link, roaming, close

    @Test func linkEventsCarryTheSilence() async throws {
        let script = LegScript()
        let transport = transport(script)
        let recorder = SessionTransportRecorder(transport)
        try await transport.connect()
        script.bootstraps[0].goSilent(for: .seconds(7))
        try await eventually { recorder.links.values.count == 2 }
        script.bootstraps[0].hearAgain()
        try await expectLinks(recorder, [.inContact, .noContact(silence: .seconds(7)), .inContact])

        await transport.rebind()
        #expect(script.bootstraps[0].rebinds == 1)
        #expect(transport.currentState == .connected, "a rebind never ends the session")
    }

    @Test func closeWhileConnectingCancelsTheAttempt() async throws {
        let script = LegScript(bootstrapFailures: [.udpUnreachable(.noResponse(afterSeconds: 8))])
        let transport = transport(script)
        await transport.close()
        await #expect(throws: TransportError.self) { try await transport.connect() }
        #expect(script.bootstraps.isEmpty && script.fallbacks.isEmpty)
        #expect(transport.currentState == .failed(.cancelled))
    }

    @Test func aSecondConnectIsRefused() async throws {
        let transport = transport(LegScript())
        try await transport.connect()
        await #expect(throws: TransportError.alreadyStarted) { try await transport.connect() }
        #expect(transport.currentState == .connected)
    }
}
