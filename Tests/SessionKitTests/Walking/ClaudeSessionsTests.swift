import Foundation
import Testing

@testable import SessionKit

@Suite struct ClaudeFollowEventTests {
    private func entry(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    @Test func theTextOfAReplyIsWhatWasSaid() {
        let line = entry([
            "type": "assistant",
            "message": ["content": [["type": "thinking", "thinking": "hm"], ["type": "text", "text": "Done.\n"]]],
        ])
        #expect(ClaudeFollowEvent.parse(line: "T 4 " + line) == .said(pane: "terminal_4", text: "Done."))
    }

    @Test func toolCallsThinkingAndSubagentsSayNothing() {
        let tool = entry(["type": "assistant", "message": ["content": [["type": "tool_use", "name": "Bash"]]]])
        let side = entry([
            "type": "assistant", "isSidechain": true, "message": ["content": [["type": "text", "text": "Sub."]]],
        ])
        let user = entry(["type": "user", "message": ["content": "\"type\":\"assistant\""]])
        #expect(ClaudeFollowEvent.parse(line: "T 4 " + tool) == nil)
        #expect(ClaudeFollowEvent.parse(line: "T 4 " + side) == nil)
        #expect(ClaudeFollowEvent.parse(line: "T 4 " + user) == nil)
        #expect(ClaudeFollowEvent.parse(line: "T 4 {not json") == nil)
    }

    @Test func statusAndGone() {
        #expect(ClaudeFollowEvent.parse(line: "S 12 idle") == .status(pane: "terminal_12", .idle))
        #expect(ClaudeFollowEvent.parse(line: "S 12 waiting") == .status(pane: "terminal_12", .waiting))
        // The turn is over; a command the agent started in the background still runs.
        #expect(ClaudeFollowEvent.parse(line: "S 12 shell") == .status(pane: "terminal_12", .idle))
        // Unknown, or missing in an older Claude Code: not "finished".
        #expect(ClaudeFollowEvent.parse(line: "S 12 compacting") == .status(pane: "terminal_12", .busy))
        #expect(ClaudeFollowEvent.parse(line: "S 12 ") == .status(pane: "terminal_12", .busy))
        #expect(ClaudeFollowEvent.parse(line: "X 3") == .gone(pane: "terminal_3"))
        #expect(ClaudeFollowEvent.parse(line: "Welcome to the host") == nil)
        #expect(ClaudeFollowEvent.parse(line: "S x idle") == nil)
    }

    @Test func discoveredPanes() {
        let out = Data("greeting\nC 4 idle\nC 87 busy\nC x idle\n".utf8)
        #expect(ClaudeSessionCommands.parseDiscover(stdout: out) == ["terminal_4", "terminal_87"])
    }
}

#if os(Linux)
/// The host's side, run for real: `sh`, a home directory laid out like Claude Code's, and
/// a process that has a Zellij pane in its environment.
@Suite(.timeLimit(.minutes(1))) struct ClaudeFollowScriptTests {
    final class Host {
        let home: URL
        let output: URL
        var processes: [Process] = []

        init() throws {
            home = FileManager.default.temporaryDirectory.appendingPathComponent("walk-" + UUID().uuidString)
            output = home.appendingPathComponent("out.txt")
            try FileManager.default.createDirectory(
                at: home.appendingPathComponent(".claude/sessions"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: home.appendingPathComponent(".claude/projects/-work"), withIntermediateDirectories: true)
            _ = FileManager.default.createFile(atPath: output.path, contents: nil)
        }

        /// Ends the helpers; they hold nothing of the test runner's output meanwhile.
        func stop() {
            // SIGKILL: the helpers inherit the test runner's blocked signals.
            for process in processes where process.isRunning { kill(process.processIdentifier, SIGKILL) }
            for process in processes { process.waitUntilExit() }
            try? FileManager.default.removeItem(at: home)
        }

        /// Something that Zellij started in a pane.
        func inPane(session: String, pane: Int, child: Bool = false) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["60"]
            var environment = ["ZELLIJ_SESSION_NAME": session, "ZELLIJ_PANE_ID": String(pane), "PATH": "/usr/bin:/bin"]
            if child { environment["CLAUDE_CODE_CHILD_SESSION"] = "1" }
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            processes.append(process)
            // Until the new process has replaced its image, `/proc` still shows the test
            // runner's environment.
            let environ = "/proc/\(process.processIdentifier)/environ"
            for _ in 0..<200 {
                if let data = FileManager.default.contents(atPath: environ),
                   String(decoding: data, as: UTF8.self).contains("ZELLIJ_PANE_ID=\(pane)") {
                    break
                }
                usleep(10_000)
            }
            return process.processIdentifier
        }

        func record(pid: Int32, session: String, status: String) throws {
            let text = #"{"pid":\#(pid),"sessionId":"\#(session)","cwd":"/work","status":"\#(status)","updatedAt":1}"#
            try Data(text.utf8).write(to: home.appendingPathComponent(".claude/sessions/\(pid).json"), options: .atomic)
        }

        func transcript(_ session: String) -> URL {
            home.appendingPathComponent(".claude/projects/-work/\(session).jsonl")
        }

        func append(_ text: String, to session: String) throws {
            let url = transcript(session)
            if !FileManager.default.fileExists(atPath: url.path) {
                _ = FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
        }

        func run(_ script: String) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", script]
            process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
            process.standardOutput = try FileHandle(forWritingTo: output)
            process.standardInput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            processes.append(process)
        }

        var lines: [String] {
            (try? String(contentsOf: output, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        }

        /// Waits until the output has `count` lines.
        func lines(_ count: Int) async -> [String] {
            for _ in 0..<150 {
                if lines.count >= count { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return lines
        }
    }

    private static let first = "11111111-1111-4111-8111-111111111111"
    private static let second = "22222222-2222-4222-8222-222222222222"

    private func said(_ text: String) -> String {
        #"{"type":"assistant","message":{"content":[{"type":"text","text":"\#(text)"}]}}"#
    }

    @Test func followsTheConversationAndTheStatusOfAPane() async throws {
        let host = try Host()
        defer { host.stop() }
        let pid = try host.inPane(session: "my work", pane: 4)
        // Other sessions' panes, and a Claude Code started by the one in the pane.
        let other = try host.inPane(session: "my work 2", pane: 4)
        let child = try host.inPane(session: "my work", pane: 4, child: true)
        try host.append(said("Before the walk.") + "\n", to: Self.first)
        try host.record(pid: pid, session: Self.first, status: "idle")
        try host.record(pid: other, session: Self.second, status: "busy")
        try host.record(pid: child, session: Self.second, status: "busy")

        try host.run(ClaudeSessionCommands.followScript(session: "my work", panes: ["terminal_4", "terminal_9"]))
        #expect(Set(await host.lines(2)) == ["S 4 idle", "X 9"])

        // A whole line, a line of the user's, and half a line.
        let user = #"{"type":"user","message":{"content":"hello"}}"#
        try host.append(said("One.") + "\n" + user + "\n" + said("Two.").prefix(30), to: Self.first)
        try host.record(pid: pid, session: Self.first, status: "busy")
        #expect(Array(await host.lines(4).dropFirst(2)) == ["T 4 " + said("One."), "S 4 busy"])
        try host.append(String(said("Two.").dropFirst(30)) + "\n", to: Self.first)
        #expect(await host.lines(5).last == "T 4 " + said("Two."))

        // `/clear`: a new session whose file comes with its first message.
        try host.record(pid: pid, session: Self.second, status: "idle")
        #expect(await host.lines(6).last == "S 4 idle")
        try? await Task.sleep(for: .milliseconds(1200))
        try host.append(user + "\n" + said("Three.") + "\n", to: Self.second)
        #expect(await host.lines(7).last == "T 4 " + said("Three."))

        // Claude Code ended.
        try FileManager.default.removeItem(at: host.home.appendingPathComponent(".claude/sessions/\(pid).json"))
        #expect(await host.lines(8).last == "X 4")
        // And was started again in the pane: what its conversation holds is old.
        try host.record(pid: pid, session: Self.first, status: "idle")
        #expect(await host.lines(9).last == "S 4 idle")
        try? await Task.sleep(for: .milliseconds(1200))
        #expect(host.lines.count == 9)
    }

    /// Claude Code 2.1.358 lists the conversations a process had before (`/clear`) after
    /// the current one, each with a `sessionId` of its own.
    @Test func followsTheCurrentConversationNotAFormerOne() async throws {
        let host = try Host()
        defer { host.stop() }
        let pid = try host.inPane(session: "work", pane: 3)
        try host.append(said("Old.") + "\n", to: Self.first)
        try host.append(said("Before the walk.") + "\n", to: Self.second)
        let record = #"{"pid":\#(pid),"sessionId":"\#(Self.second)","cwd":"/work","status":"idle","#
            + #""formerNames":[{"name":"a","until":1,"sessionId":"\#(Self.first)"}],"promptedAt":1}"#
        try Data(record.utf8).write(
            to: host.home.appendingPathComponent(".claude/sessions/\(pid).json"), options: .atomic)

        try host.run(ClaudeSessionCommands.followScript(session: "work", panes: ["terminal_3"]))
        #expect(await host.lines(1) == ["S 3 idle"])
        try host.append(said("Not this.") + "\n", to: Self.first)
        try host.append(said("This.") + "\n", to: Self.second)
        #expect(await host.lines(2).last == "T 3 " + said("This."))
    }

    @Test func discoverNamesThePanesWithAClaudeCode() async throws {
        let host = try Host()
        defer { host.stop() }
        let pid = try host.inPane(session: "work", pane: 7)
        let other = try host.inPane(session: "play", pane: 8)
        try host.record(pid: pid, session: Self.first, status: "idle")
        try host.record(pid: other, session: Self.second, status: "idle")
        try host.run(ClaudeSessionCommands.discoverScript(session: "work"))
        #expect(await host.lines(1) == ["C 7 idle"])
    }
}
#endif
