import Foundation
import Testing

@testable import SessionKit

@Suite struct SessionRestoreTests {
    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "moshammer-restore-\(UUID().uuidString)").appending(path: "sessions.json")
    }

    @Test func roundTrip() {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = SessionRestoreStore(fileURL: url)
        #expect(store.load() == nil)

        let state = SessionRestoreState(
            sessions: [
                SessionRestoreRecord(profileID: "dev"),
                SessionRestoreRecord(profileID: "dev", startupCommand: "zellij attach 'it'\\''s'", detail: "it's"),
            ], activeIndex: 1, terminalShown: true)
        store.save(state)
        #expect(store.load() == state)

        // No sessions: no file.
        store.save(SessionRestoreState(sessions: [], activeIndex: nil, terminalShown: false))
        #expect(store.load() == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func theFileHoldsNoSecretsOnlyTheseFields() throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        SessionRestoreStore(fileURL: url).save(
            SessionRestoreState(
                sessions: [SessionRestoreRecord(profileID: "dev", startupCommand: "x", detail: "y")], activeIndex: 0,
                terminalShown: false))
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        #expect(Set(object?.keys.map { $0 } ?? []) == ["version", "sessions", "activeIndex", "terminalShown"])
        let session = (object?["sessions"] as? [[String: Any]])?.first
        #expect(Set(session?.keys.map { $0 } ?? []) == ["profileID", "startupCommand", "detail"])
    }

    @Test func unreadableOrNewerFilesAreIgnored() throws {
        let url = temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let store = SessionRestoreStore(fileURL: url)
        try Data("not json".utf8).write(to: url)
        #expect(store.load() == nil)
        try Data(#"{"version":99,"sessions":[{"profileID":"a"}],"terminalShown":true}"#.utf8).write(to: url)
        #expect(store.load() == nil)
        try Data(#"{"version":1,"sessions":[{"profileID":"a"}],"terminalShown":true}"#.utf8).write(to: url)
        #expect(store.load()?.sessions == [SessionRestoreRecord(profileID: "a")])
    }
}
