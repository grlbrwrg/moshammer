import Foundation
import KeyStore
import MoshKit
import MoshammerConfig
import Testing
import Transport

@testable import SessionKit

@Suite struct MoshSnapshotStoreTests {
    static func snapshot(port: Int = 60001, hostState: UInt64 = 5) -> MoshSessionSnapshot {
        MoshSessionSnapshot(
            host: "192.0.2.1", port: port, key: Data(repeating: 0xA7, count: 16), sequenceFloor: 1 << 40,
            inputAckedState: 3, hostState: hostState, cols: 80, rows: 24, createdAt: Date(timeIntervalSince1970: 1))
    }

    @Test func aStoredSnapshotIsClaimedOnceAtATime() async throws {
        let store = makeSnapshotStore()
        let owner = await store.takeOver("s1")
        #expect(await store.save(Self.snapshot(), for: owner))
        // The session that wrote it is still running: nobody else may resume it.
        #expect(await store.claim("s1") == nil)

        await store.release(owner, delete: false)
        let claim = try #require(await store.claim("s1"))
        #expect(claim.snapshot == Self.snapshot())
        // Never twice at the same time.
        #expect(await store.claim("s1") == nil)
        #expect(await store.claim("s1") == nil)

        // After the first user let go (a resume that failed), it can be tried again.
        await store.release(claim.lease, delete: false)
        #expect(await store.claim("s1") != nil)
    }

    @Test func concurrentClaimsGiveExactlyOneWinner() async {
        let store = makeSnapshotStore()
        let owner = await store.takeOver("s1")
        await store.save(Self.snapshot(), for: owner)
        await store.release(owner, delete: false)
        let winners = await withTaskGroup(of: Bool.self) { group -> Int in
            for _ in 0..<20 { group.addTask { await store.claim("s1") != nil } }
            var count = 0
            for await won in group where won { count += 1 }
            return count
        }
        #expect(winners == 1)
    }

    @Test func aNewSessionTakesTheKeyOverAndOldLeasesAreVoid() async throws {
        let store = makeSnapshotStore()
        let old = await store.takeOver("s1")
        await store.save(Self.snapshot(port: 60001), for: old)

        // The session was replaced (a new bootstrap) while the old transport still shuts down.
        let new = await store.takeOver("s1")
        #expect(await store.save(Self.snapshot(port: 60002), for: new))
        #expect(await !store.isCurrent(old))
        // The old transport can neither overwrite nor delete the new session's snapshot.
        #expect(await !store.save(Self.snapshot(port: 60001, hostState: 99), for: old))
        await store.release(old, delete: true)
        #expect(await store.hasSnapshot("s1"))

        await store.release(new, delete: false)
        #expect(try #require(await store.claim("s1")).snapshot.port == 60002)
    }

    @Test func releaseWithDeleteForgetsTheSession() async {
        let store = makeSnapshotStore()
        let lease = await store.takeOver("s1")
        await store.save(Self.snapshot(), for: lease)
        await store.release(lease, delete: true)
        #expect(await !store.hasSnapshot("s1"))
        #expect(await store.claim("s1") == nil)
        // The key is free again.
        let next = await store.takeOver("s1")
        #expect(await store.save(Self.snapshot(), for: next))
    }

    @Test func discardOnlyRemovesWhatNobodyHolds() async {
        let store = makeSnapshotStore()
        let lease = await store.takeOver("held")
        await store.save(Self.snapshot(), for: lease)
        await store.discard("held")
        #expect(await store.hasSnapshot("held"))
        await store.release(lease, delete: false)
        await store.discard("held")
        #expect(await !store.hasSnapshot("held"))
    }

    @Test func pruneRemovesSnapshotsOfSessionsThatNoLongerExist() async {
        let storage = InMemorySecretStorage()
        let first = MoshSnapshotStore(storage: storage)
        for key in ["a", "b", "c"] {
            let lease = await first.takeOver(key)
            await first.save(Self.snapshot(), for: lease)
        }
        // The next run of the app: only "b" is still a session.
        let second = MoshSnapshotStore(storage: storage)
        await second.prune(keeping: ["b"])
        #expect(await !second.hasSnapshot("a"))
        #expect(await second.hasSnapshot("b"))
        #expect(await !second.hasSnapshot("c"))
        // And the list of keys followed.
        let third = MoshSnapshotStore(storage: storage)
        await third.prune(keeping: [])
        #expect(await !third.hasSnapshot("b"))
    }

    @Test func anUnreadableOrNewerSnapshotIsRemovedNotResumed() async throws {
        let storage = InMemorySecretStorage()
        try await storage.setData(Data("not json".utf8), for: MoshSnapshotStore.account(for: "bad"))
        var newer = Self.snapshot()
        newer.version = MoshSessionSnapshot.currentVersion + 1
        try await storage.setData(JSONEncoder().encode(newer), for: MoshSnapshotStore.account(for: "newer"))

        let store = MoshSnapshotStore(storage: storage)
        #expect(await store.claim("bad") == nil)
        #expect(await store.claim("newer") == nil)
        #expect(try await storage.data(for: MoshSnapshotStore.account(for: "bad")) == nil)
        #expect(try await storage.data(for: MoshSnapshotStore.account(for: "newer")) == nil)
        #expect(await store.claim("missing") == nil)
    }

    /// Secret storage that refuses writes, as the Keychain does while the device is locked.
    actor LockedStorage: SecretStorage {
        struct Locked: Error {}
        private var entries: [String: Data] = [:]
        private var locked = false

        func setLocked(_ locked: Bool) { self.locked = locked }
        func data(for account: String) throws -> Data? { entries[account] }
        func setData(_ data: Data, for account: String) throws {
            if locked { throw Locked() }
            entries[account] = data
        }
        func deleteData(for account: String) throws {
            if locked { throw Locked() }
            entries[account] = nil
        }
    }

    @Test func aRefusedWriteKeepsThePreviousSnapshot() async throws {
        let storage = LockedStorage()
        let store = MoshSnapshotStore(storage: storage)
        let lease = await store.takeOver("s1")
        #expect(await store.save(Self.snapshot(hostState: 1), for: lease))
        await storage.setLocked(true)
        #expect(await !store.save(Self.snapshot(hostState: 2), for: lease))
        await storage.setLocked(false)
        await store.release(lease, delete: false)
        // Stale, but a snapshot may be: resuming never reuses a nonce.
        #expect(try #require(await store.claim("s1")).snapshot.hostState == 1)
    }

    // MARK: The restore file

    @Test func theRestoreRecordRefersToTheSnapshotAndNeverContainsIt() throws {
        let snapshot = Self.snapshot()
        let record = SessionRestoreRecord(
            profileID: "devbox", startupCommand: "zellij attach 'work'", detail: "work", moshSnapshot: "3F2A-key")
        let state = SessionRestoreState(sessions: [record], activeIndex: 0, terminalShown: true, cols: 60, rows: 30)
        let json = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        #expect(json.contains("3F2A-key"))
        // Neither the session key (in any of its encodings) nor where the server listens.
        #expect(!json.contains(snapshot.key.base64EncodedString()))
        #expect(!json.contains(String(snapshot.port)))
        #expect(!json.contains(snapshot.host))
        #expect(try JSONDecoder().decode(SessionRestoreState.self, from: Data(json.utf8)) == state)
    }

    @Test func restoreFilesFromBeforeM6StillLoad() throws {
        let old = #"{"version":1,"sessions":[{"profileID":"devbox","detail":"work"}],"activeIndex":0,"terminalShown":true}"#
        let state = try JSONDecoder().decode(SessionRestoreState.self, from: Data(old.utf8))
        #expect(state.sessions == [SessionRestoreRecord(profileID: "devbox", detail: "work")])
        #expect(state.sessions[0].moshSnapshot == nil)
    }
}

@Suite struct MoshSessionPolicyTests {
    // MARK: Fallback decision table

    @Test func fallsBackWhenMoshItselfIsTheProblem() {
        let table: [(MoshError, String)] = [
            (.udpUnreachable(.noResponse(afterSeconds: 8)), "Mosh unreachable (UDP blocked?) — using SSH"),
            (.udpUnreachable(.portUnreachable), "Mosh unreachable (UDP blocked?) — using SSH"),
            (.serverNotInstalled, "mosh-server not found on the host — using SSH"),
            (.serverLocaleNotUTF8, "No UTF-8 locale for mosh-server — using SSH"),
            (.serverPortUnavailable, "mosh-server got no UDP port — using SSH"),
            (.bootstrapFailed(exitStatus: 1, detail: "boom"), "mosh-server did not start — using SSH"),
            (.invalidServerReply, "mosh-server did not start — using SSH"),
            (.addressResolutionFailed(host: "h"), "Mosh could not open UDP — using SSH"),
            (.socketFailure(detail: "x"), "Mosh could not open UDP — using SSH"),
        ]
        for (error, notice) in table {
            let fallback = MoshSessionPolicy.fallback(for: error)
            #expect(fallback?.notice == notice, "\(error)")
            #expect(fallback?.detail == error.userMessage)
        }
    }

    @Test func neverFallsBackWhenSSHItselfFailedOrTheSessionIsOver() {
        let host = SSHHostKey(keyType: "ssh-ed25519", blob: Data([1, 2, 3]))
        let never: [MoshError] = [
            .ssh(.authenticationFailed),
            .ssh(.hostKeyMismatch(HostKeyMismatch(host: "h", port: 22, presented: host, knownFingerprints: []))),
            .ssh(.hostKeyUnknown(host)), .ssh(.hostKeyRejected(host)), .ssh(.signingFailed(detail: nil)),
            .ssh(.connectionRefused), .ssh(.hostUnreachable(detail: nil)), .ssh(.dnsFailure(host: "h")),
            .ssh(.timeout(.connect)), .ssh(.cancelled), .serverGone, .silenceTimeout, .invalidSnapshot,
            .sequenceExhausted,
        ]
        for error in never {
            #expect(MoshSessionPolicy.fallback(for: error) == nil, "\(error)")
        }
    }

    // MARK: Failed resume

    @Test func aFailedResumeOfAZellijSessionStartsANewOne() {
        // The server said so (ICMP) or the snapshot is unusable: forget it at once.
        for error in [MoshError.udpUnreachable(.portUnreachable), .serverGone, .invalidSnapshot, .sequenceExhausted] {
            #expect(
                MoshSessionPolicy.afterFailedResume(error, resumesRemoteSession: true)
                    == .startNewSession(snapshotIsDead: true), "\(error)")
        }
        // Only silence: the snapshot is kept until SSH shows that the host is reachable.
        for error in [MoshError.udpUnreachable(.noResponse(afterSeconds: 8)), .socketFailure(detail: "x"), .silenceTimeout] {
            #expect(
                MoshSessionPolicy.afterFailedResume(error, resumesRemoteSession: true)
                    == .startNewSession(snapshotIsDead: false), "\(error)")
        }
    }

    @Test func aFailedResumeOfAPlainShellEndsTheSessionOnlyWhenItIsCertain() {
        #expect(
            MoshSessionPolicy.afterFailedResume(.udpUnreachable(.portUnreachable), resumesRemoteSession: false)
                == .reportSessionGone(afterHostCheck: false))
        #expect(
            MoshSessionPolicy.afterFailedResume(
                .udpUnreachable(.noResponse(afterSeconds: 8)), resumesRemoteSession: false)
                == .reportSessionGone(afterHostCheck: true))
        #expect(MoshSessionPolicy.afterFailedResume(.ssh(.cancelled), resumesRemoteSession: false) == .stop)
        #expect(MoshSessionPolicy.afterFailedResume(.ssh(.cancelled), resumesRemoteSession: true) == .stop)
    }

    // MARK: Profile → mosh-server

    @Test func serverConfigFromTheProfilesMoshSettings() {
        let defaults = MoshSessionPolicy.serverConfig(settings: MoshSettings(), startup: nil)
        #expect(defaults.command == "mosh-server")
        #expect(defaults.locales == ["en_US.UTF-8", "C.UTF-8"])
        #expect(defaults.portRange == nil)

        let custom = MoshSessionPolicy.serverConfig(
            settings: MoshSettings(
                serverCommand: " /usr/local/bin/mosh-server ", udpPortRange: UDPPortRange(61001, 61011),
                locale: "de_DE.UTF-8"),
            startup: SSHStartupCommand("zellij attach -c main"))
        #expect(custom.command == "/usr/local/bin/mosh-server")
        #expect(custom.locales == ["de_DE.UTF-8", "C.UTF-8", "en_US.UTF-8"])
        #expect(custom.portRange == 61001...61011)

        // A range the validation would reject is not passed on.
        let bad = MoshSessionPolicy.serverConfig(
            settings: MoshSettings(serverCommand: "", udpPortRange: UDPPortRange(61011, 61001)), startup: nil)
        #expect(bad.portRange == nil)
        #expect(bad.command == "mosh-server")
    }

    @Test func theStartupCommandRunsInTheLoginShellLikeOverSSH() {
        // mosh-server executes an argument vector: the command line stays one argument and
        // reaches the login shell unchanged, whatever it contains.
        let command = "zellij attach -c 'it'\\''s mine'"
        guard case .argv(let argv) = MoshSessionPolicy.startupCommand(SSHStartupCommand(command)) else {
            Issue.record("expected an argument vector")
            return
        }
        #expect(argv.count == 4)
        #expect(argv[0] == "/bin/sh" && argv[1] == "-c")
        #expect(argv[2] == "export COLORTERM=truecolor; exec \"${SHELL:-/bin/sh}\" -lc \"$0\"")
        #expect(argv[3] == command)

        let config = MoshSessionPolicy.serverConfig(settings: MoshSettings(), startup: SSHStartupCommand(command))
        let line = MoshBootstrap.command(config, locale: "C.UTF-8")
        #expect(line.hasSuffix("-- '/bin/sh' '-c' " + SSHShellQuoting.singleQuoted(argv[2]) + " " + SSHShellQuoting.singleQuoted(command)))

        // No startup command: a login shell, with the same environment.
        #expect(
            MoshSessionPolicy.startupCommand(nil)
                == .argv(["/bin/sh", "-c", "export COLORTERM=truecolor; exec \"${SHELL:-/bin/sh}\" -l"]))
        guard case .argv(let plain) = MoshSessionPolicy.startupCommand(SSHStartupCommand("top", runInLoginShell: false))
        else { return }
        #expect(plain[2].hasSuffix("exec /bin/sh -c \"$0\""))
    }

    @Test func theStrayServerIsOnlyKilledWhenItIsAMoshServer() {
        let command = MoshSessionPolicy.strayServerKillCommand(processID: 4711)
        #expect(command == "case \"$(ps -o comm= -p 4711 2>/dev/null)\" in *mosh-server*) kill 4711;; esac; true")
    }
}
