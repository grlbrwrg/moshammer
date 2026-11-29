import Foundation
import Testing

@testable import Transport

private func key(_ byte: UInt8, type: String = "ssh-ed25519") -> SSHHostKey {
    SSHHostKey(keyType: type, blob: Data(repeating: byte, count: 51))
}

@Suite struct HostKeyFingerprintCommandTests {
    /// What the "Unknown host" prompt tells the user to run on the server.
    @Test func theCommandNamesTheFileOfTheKeyType() {
        #expect(key(1).fingerprintCommand == "ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub")
        #expect(key(1, type: "ecdsa-sha2-nistp256").fingerprintCommand == "ssh-keygen -lf /etc/ssh/ssh_host_ecdsa_key.pub")
        #expect(key(1, type: "ecdsa-sha2-nistp384").fingerprintCommand == "ssh-keygen -lf /etc/ssh/ssh_host_ecdsa_key.pub")
        // A type without a usual file name: no guess.
        #expect(key(1, type: "ssh-future").fingerprintCommand == nil)
    }
}

/// Counts how often the user was asked.
private actor Prompts {
    private(set) var seen: [HostKeyPrompt] = []
    func record(_ prompt: HostKeyPrompt) { self.seen.append(prompt) }
}

private struct FailingStore: KnownHostsStore {
    struct Failure: Error {}
    var failOnRead: Bool
    func knownKeys(host: String, port: Int) async throws -> [SSHHostKey] {
        if self.failOnRead { throw Failure() }
        return []
    }
    func add(_ key: SSHHostKey, host: String, port: Int) async throws { throw Failure() }
    func removeAll(host: String, port: Int) async throws { throw Failure() }
}

@Suite struct KnownHostsTests {
    @Test func evaluateRules() {
        let a = key(1)
        let b = key(2)
        #expect(KnownHostsCheck.evaluate(known: [], presented: a) == .unknown)
        #expect(KnownHostsCheck.evaluate(known: [a], presented: a) == .match)
        #expect(KnownHostsCheck.evaluate(known: [b, a], presented: a) == .match)
        #expect(
            KnownHostsCheck.evaluate(known: [b], presented: a)
                == .mismatch(knownFingerprints: [b.fingerprintSHA256])
        )
        // Same bytes under another key type is not a match, and a host that is known with one
        // type must not silently get a second one.
        let other = key(1, type: "ecdsa-sha2-nistp256")
        #expect(
            KnownHostsCheck.evaluate(known: [a], presented: other)
                == .mismatch(knownFingerprints: [a.fingerprintSHA256])
        )
    }

    @Test func fingerprintMatchesOpenSSH() throws {
        // Values from docker/test-keys/README.md (ssh-keygen -lf).
        let expected = [
            "ssh_host_ed25519_key.pub": "SHA256:dU4aJhLX5XGCG7h9mlPTgrj4k2QGfCIq747AytYSnFA",
            "ssh_host_ecdsa_key.pub": "SHA256:VuyYj/zLzLzYc66G6Lz/+/8ofIVYcV3IglLU+C/55q0",
        ]
        for (file, fingerprint) in expected {
            let line = try String(contentsOf: TestKeys.directory.appending(path: "host/\(file)"), encoding: .utf8)
            let key = try #require(SSHHostKey(openSSH: line))
            #expect(key.fingerprintSHA256 == fingerprint)
            #expect(line.hasPrefix(key.openSSHString))
        }
        #expect(SSHHostKey(openSSH: "ssh-ed25519") == nil)
        #expect(SSHHostKey(openSSH: "ssh-ed25519 not*base64") == nil)
    }

    @Test func firstUseAsksOnceThenRemembers() async {
        let store = InMemoryKnownHostsStore()
        let prompts = Prompts()
        let verifier = TrustOnFirstUseVerifier(store: store) { prompt in
            await prompts.record(prompt)
            return true
        }
        let presented = key(7)

        #expect(await verifier.verify(host: "Example.org", port: 22, key: presented) == .accept)
        #expect(await prompts.seen == [HostKeyPrompt(host: "Example.org", port: 22, key: presented)])
        #expect(await store.knownKeys(host: "example.org", port: 22) == [presented])

        #expect(await verifier.verify(host: "example.org", port: 22, key: presented) == .accept)
        #expect(await prompts.seen.count == 1)

        // Another port is another host.
        #expect(await verifier.verify(host: "example.org", port: 2222, key: presented) == .accept)
        #expect(await prompts.seen.count == 2)
    }

    @Test func declinedKeyIsNotStored() async {
        let store = InMemoryKnownHostsStore()
        let verifier = TrustOnFirstUseVerifier(store: store) { _ in false }
        #expect(await verifier.verify(host: "h", port: 22, key: key(1)) == .reject(.declined))
        #expect(await store.knownKeys(host: "h", port: 22).isEmpty)
    }

    @Test func unknownHostWithoutDecisionHandler() async {
        let store = InMemoryKnownHostsStore()
        let verifier = TrustOnFirstUseVerifier(store: store, decideUnknownHost: nil)
        #expect(await verifier.verify(host: "h", port: 22, key: key(1)) == .reject(.unknownHost))
        #expect(await store.knownKeys(host: "h", port: 22).isEmpty)
    }

    @Test func mismatchIsAHardFailAndNeverPrompts() async {
        let store = InMemoryKnownHostsStore()
        let trusted = key(1)
        await store.add(trusted, host: "h", port: 22)
        let prompts = Prompts()
        let verifier = TrustOnFirstUseVerifier(store: store) { prompt in
            await prompts.record(prompt)
            return true
        }

        let verdict = await verifier.verify(host: "h", port: 22, key: key(2))
        #expect(verdict == .reject(.mismatch(knownFingerprints: [trusted.fingerprintSHA256])))
        #expect(await prompts.seen.isEmpty)
        #expect(await store.knownKeys(host: "h", port: 22) == [trusted])

        // Only removing the stored key deliberately allows a new first-use decision.
        await store.removeAll(host: "h", port: 22)
        #expect(await verifier.verify(host: "h", port: 22, key: key(2)) == .accept)
        #expect(await prompts.seen.count == 1)
    }

    @Test func storeFailuresReject() async {
        let read = TrustOnFirstUseVerifier(store: FailingStore(failOnRead: true)) { _ in true }
        #expect(await read.verify(host: "h", port: 22, key: key(1)) == .reject(.storeFailure(detail: "read failed")))
        let write = TrustOnFirstUseVerifier(store: FailingStore(failOnRead: false)) { _ in true }
        #expect(await write.verify(host: "h", port: 22, key: key(1)) == .reject(.storeFailure(detail: "write failed")))
    }
}
