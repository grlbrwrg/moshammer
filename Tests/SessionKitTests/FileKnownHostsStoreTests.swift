import Foundation
import Testing
import Transport

@testable import SessionKit

@Suite struct FileKnownHostsStoreTests {
    private let key1 = SSHHostKey(keyType: "ssh-ed25519", blob: Data([1, 2, 3, 4]))
    private let key2 = SSHHostKey(keyType: "ecdsa-sha2-nistp256", blob: Data([9, 8, 7]))

    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "moshammer-known-hosts-\(UUID().uuidString)")
            .appending(path: "known_hosts.json")
    }

    @Test func startsEmptyWithoutAFile() async throws {
        let store = FileKnownHostsStore(fileURL: temporaryFile())
        #expect(try await store.knownKeys(host: "example.org", port: 22).isEmpty)
    }

    @Test func persistsAcrossInstances() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = FileKnownHostsStore(fileURL: url)
        try await store.add(key1, host: "Example.org", port: 22)
        try await store.add(key1, host: "example.org", port: 22)  // duplicate
        try await store.add(key2, host: "example.org", port: 22)
        try await store.add(key2, host: "example.org", port: 2222)

        let reopened = FileKnownHostsStore(fileURL: url)
        #expect(try await reopened.knownKeys(host: "EXAMPLE.org", port: 22) == [key1, key2])
        #expect(try await reopened.knownKeys(host: "example.org", port: 2222) == [key2])
        #expect(try await reopened.knownKeys(host: "other", port: 22).isEmpty)
    }

    @Test func removeAllForgetsOneEndpoint() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = FileKnownHostsStore(fileURL: url)
        try await store.add(key1, host: "a", port: 22)
        try await store.add(key2, host: "a", port: 2222)
        try await store.removeAll(host: "A", port: 22)

        let reopened = FileKnownHostsStore(fileURL: url)
        #expect(try await reopened.knownKeys(host: "a", port: 22).isEmpty)
        #expect(try await reopened.knownKeys(host: "a", port: 2222) == [key2])
    }

    @Test func corruptedFileIsAnErrorAndIsNotOverwritten() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let garbage = Data("not json".utf8)
        try garbage.write(to: url)

        let store = FileKnownHostsStore(fileURL: url)
        await #expect(throws: FileKnownHostsStore.StoreError.corrupted) {
            try await store.knownKeys(host: "a", port: 22)
        }
        await #expect(throws: FileKnownHostsStore.StoreError.corrupted) {
            try await store.add(key1, host: "a", port: 22)
        }
        #expect(try Data(contentsOf: url) == garbage)
    }

    @Test func worksWithTheTrustOnFirstUseVerifier() async throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let trusting = TrustOnFirstUseVerifier(store: FileKnownHostsStore(fileURL: url)) { _ in true }
        #expect(await trusting.verify(host: "a", port: 22, key: key1) == .accept)

        // A new instance never asks again, and hard-fails on another key.
        let strict = TrustOnFirstUseVerifier(store: FileKnownHostsStore(fileURL: url)) { _ in
            Issue.record("must not ask for a known host")
            return true
        }
        #expect(await strict.verify(host: "a", port: 22, key: key1) == .accept)
        #expect(
            await strict.verify(host: "a", port: 22, key: key2)
                == .reject(.mismatch(knownFingerprints: [key1.fingerprintSHA256])))
    }
}
