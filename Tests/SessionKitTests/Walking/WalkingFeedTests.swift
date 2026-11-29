import Foundation
import Synchronization
import Testing
import Transport

@testable import SessionKit

/// A scripted side channel: tests feed the stream and answer the commands.
final class FakeWalkingHost: WalkingHost {
    struct Storage {
        var commands: [String] = []
        var streams: [AsyncThrowingStream<Data, any Error>.Continuation] = []
        var streamCommands: [String] = []
        var exitStatus = 0
    }

    private let storage = Mutex(Storage())
    private let opened: AsyncStream<Void>
    private let openedContinuation: AsyncStream<Void>.Continuation

    init() {
        (opened, openedContinuation) = AsyncStream.makeStream(of: Void.self)
    }

    var commands: [String] { storage.withLock { $0.commands } }
    var streamCommands: [String] { storage.withLock { $0.streamCommands } }
    func setExitStatus(_ status: Int) { storage.withLock { $0.exitStatus = status } }

    func run(_ command: String) async throws -> SSHExecResult {
        let status = storage.withLock {
            $0.commands.append(command)
            return $0.exitStatus
        }
        return SSHExecResult(stdout: Data(), stderr: Data(), exitStatus: status, exitSignal: nil, truncated: false)
    }

    func stream(_ command: String) -> AsyncThrowingStream<Data, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self, throwing: (any Error).self)
        storage.withLock {
            $0.streams.append(continuation)
            $0.streamCommands.append(command)
        }
        openedContinuation.yield()
        return stream
    }

    /// Waits until the feed has opened its `count`th stream.
    func waitForStream(_ count: Int) async {
        if storage.withLock({ $0.streams.count }) >= count { return }
        for await _ in opened where storage.withLock({ $0.streams.count }) >= count { return }
    }

    /// The agent in `pane` wrote `text`.
    func said(_ pane: Int, _ text: String) {
        let entry: [String: Any] = ["type": "assistant", "message": ["content": [["type": "text", "text": text]]]]
        let line = Data("T \(pane) ".utf8) + (try! JSONSerialization.data(withJSONObject: entry)) + Data("\n".utf8)
        storage.withLock { $0.streams.last }?.yield(line)
    }

    func raw(_ text: String) {
        storage.withLock { $0.streams.last }?.yield(Data(text.utf8))
    }

    func fail() {
        storage.withLock { $0.streams.last }?.finish(throwing: TransportError.connectionLost(detail: nil))
    }
}

@Suite(.timeLimit(.minutes(1))) struct WalkingFeedTests {
    private func next(_ iterator: inout AsyncStream<WalkingFeed.Event>.AsyncIterator, _ count: Int) async -> [WalkingFeed.Event] {
        var events: [WalkingFeed.Event] = []
        while events.count < count, let event = await iterator.next() { events.append(event) }
        return events
    }

    @Test func linesBecomeEventsPerPane() async {
        let host = FakeWalkingHost()
        let feed = WalkingFeed(host: host, session: "work", panes: ["terminal_1", "terminal_2", "terminal_3"], now: { 0 })
        var events = feed.events().makeAsyncIterator()
        await host.waitForStream(1)
        #expect(host.streamCommands.first == ClaudeSessionCommands.follow(
            session: "work", panes: ["terminal_1", "terminal_2", "terminal_3"]))

        host.raw("S 1 idle\nS 2 idle\nX 3\na greeting\nS 9 busy\n")
        host.said(9, "Not ours.")
        host.raw("S 2 busy\n")
        host.said(2, "The tests\npass.\n\n```\ncode\n```\n\nAll of them.")
        host.raw("S 1 waiting\nX 1\nX 3\nS 3 idle\n")
        #expect(await next(&events, 10) == [
            .activity(pane: "terminal_1", .idle),
            .activity(pane: "terminal_2", .idle),
            .noAgent("terminal_3"),
            .activity(pane: "terminal_2", .working),
            .pane("terminal_2", .said("The tests pass.")),
            .pane("terminal_2", .said("All of them.")),
            .activity(pane: "terminal_1", .askingPermission),
            .pane("terminal_1", .waiting),
            .paneClosed("terminal_1"),
            // Said once; an agent that comes to the pane later is followed.
            .activity(pane: "terminal_3", .idle),
        ])
    }

    @Test func aLostStreamIsStartedAgainAndTheStatusThenIsOld() async {
        let host = FakeWalkingHost()
        let slept = Mutex<[Duration]>([])
        let feed = WalkingFeed(
            host: host, session: "work", panes: ["terminal_1"], now: { 0 },
            sleep: { duration in
                // The ticker's sleeps are real; the pauses between attempts are not.
                if duration == .milliseconds(500) { try await Task.sleep(for: duration) } else { slept.withLock { $0.append(duration) } }
            })
        var events = feed.events().makeAsyncIterator()
        await host.waitForStream(1)
        host.raw("S 1 idle\n")
        host.said(1, "One.")
        #expect(await next(&events, 2) == [.activity(pane: "terminal_1", .idle), .pane("terminal_1", .said("One."))])

        host.fail()
        await host.waitForStream(2)
        // No line yet: the next attempt fails too, and is not announced again.
        host.fail()
        await host.waitForStream(3)
        // The agent is waiting when we are back: not announced, it may be old.
        host.raw("S 1 waiting\n")
        host.said(1, "Three.")
        #expect(await next(&events, 4) == [
            .interrupted, .resumed, .activity(pane: "terminal_1", .askingPermission), .pane("terminal_1", .said("Three.")),
        ])
        #expect(slept.withLock { $0 } == [.seconds(1), .seconds(2)])
    }

    @Test func aHostThatNeverAnsweredIsUnreachableNotLost() async {
        let host = FakeWalkingHost()
        let feed = WalkingFeed(
            host: host, session: "work", panes: ["terminal_1"], now: { 0 },
            sleep: { duration in if duration == .milliseconds(500) { try await Task.sleep(for: duration) } })
        var events = feed.events().makeAsyncIterator()
        await host.waitForStream(1)
        host.fail()
        await host.waitForStream(2)
        host.raw("X 1\n")
        #expect(await next(&events, 3) == [.unreachable, .resumed, .noAgent("terminal_1")])
        host.fail()
        #expect(await next(&events, 1) == [.interrupted])
    }

    @Test func pausesGrowToHalfAMinute() {
        #expect((0...7).map(WalkingFeed.retryDelay) == [1, 2, 4, 8, 16, 30, 30, 30].map(Duration.seconds))
    }

    @Test func theEndOfATurnIsReportedByTheTicker() async {
        let host = FakeWalkingHost()
        let clock = Mutex(0.0)
        let feed = WalkingFeed(
            host: host, session: "work", panes: ["terminal_1"], now: { clock.withLock { $0 } },
            sleep: { _ in try await Task.sleep(for: .milliseconds(10)) })
        var events = feed.events().makeAsyncIterator()
        await host.waitForStream(1)
        host.raw("S 1 idle\nS 1 busy\nS 1 idle\n")
        #expect(await next(&events, 3) == [
            .activity(pane: "terminal_1", .idle), .activity(pane: "terminal_1", .working), .activity(pane: "terminal_1", .idle),
        ])
        clock.withLock { $0 = 10 }
        #expect(await next(&events, 1) == [.pane("terminal_1", .finished(spoke: false))])
    }

    @Test func sendingPastesThenPressesEnter() async throws {
        let host = FakeWalkingHost()
        let feed = WalkingFeed(host: host, session: "my work", panes: ["terminal_1"], sleep: { _ in })
        try await feed.send("it's done", to: "terminal_1")
        #expect(host.commands == [
            ZellijPaneCommands.paste(session: "my work", pane: "terminal_1", text: "it's done"),
            ZellijPaneCommands.enter(session: "my work", pane: "terminal_1"),
        ])
        host.setExitStatus(1)
        await #expect(throws: WalkingFeed.SendError.failed("The message could not be typed into the pane.")) {
            try await feed.send("again", to: "terminal_1")
        }
        // Enter is not pressed after a paste that failed.
        #expect(host.commands.count == 3)
    }
}

/// The side channel against a real Zellij on the test server.
///
/// Runs only with `MOSHAMMER_INTEROP=1` and the server from `docker/` up.
@Suite(
    .enabled(if: ProcessInfo.processInfo.environment["MOSHAMMER_INTEROP"] == "1"), .serialized,
    .timeLimit(.minutes(2)))
struct WalkingInteropTests {
    typealias Probe = CursorProbeInteropTests

    @Test func aPaneIsListedFollowedAndTypedInto() async throws {
        let knownHosts = FileManager.default.temporaryDirectory
            .appending(path: "moshammer-walk-\(UUID().uuidString)").appending(path: "known_hosts.json")
        defer { try? FileManager.default.removeItem(at: knownHosts.deletingLastPathComponent()) }
        let host = SSHWalkingHost { try await SSHConnection.connect(Probe.connection, hostKeyVerifier: Probe.verifier(knownHosts)) }
        let name = "walk-\(UInt32.random(in: 0..<UInt32.max))"
        func shell(_ command: String) async throws -> SSHExecResult {
            try await host.run(SSHStartupCommand(command).execString)
        }

        _ = try await shell("zellij attach -b \(name)")
        do {
            // The pane exists a moment after the session.
            var panes: [ZellijPane] = []
            for _ in 0..<50 where panes.isEmpty {
                let result = try await host.run(ZellijPaneCommands.list(session: name))
                if case .panes(let found) = ZellijPaneCommands.parseList(
                    stdout: result.stdout, stderr: result.stderrText, exitStatus: result.exitStatus) {
                    panes = found
                }
                if panes.isEmpty { try await Task.sleep(for: .milliseconds(200)) }
            }
            let pane = try #require(panes.first?.id)
            #expect(pane.hasPrefix("terminal_"))

            let gone = try await host.run(ZellijPaneCommands.list(session: name + "-gone"))
            #expect(ZellijPaneCommands.parseList(stdout: gone.stdout, stderr: gone.stderrText, exitStatus: gone.exitStatus)
                == .noSuchSession)

            // No Claude Code on the test server: the pane's shell stands in for one, with
            // the files Claude Code keeps (`ClaudeSessionCommands`).
            let id = "0a0b0c0d-1111-4222-8333-\(String(name.dropFirst(5)).padding(toLength: 12, withPad: "0", startingAt: 0))"
            let transcript = "$HOME/.claude/projects/-walk/\(id).jsonl"
            let feed = WalkingFeed(host: host, session: name, panes: [pane])
            try await feed.send(
                "mkdir -p ~/.claude/sessions ~/.claude/projects/-walk; : > \(transcript); "
                    + #"echo '{"pid":'$$',"sessionId":""# + id + #"","status":"idle"}' > ~/.claude/sessions/$$.json"#,
                to: pane)
            try await Task.sleep(for: .seconds(1))
            let discovered = try await host.run(ClaudeSessionCommands.discover(session: name))
            #expect(ClaudeSessionCommands.parseDiscover(stdout: discovered.stdout) == [pane])

            let found = Task { () -> String? in
                for await event in feed.events() {
                    if case .pane(_, .said(let text)) = event { return text }
                }
                return nil
            }
            // Let the follower find the conversation: what is in it before is old.
            try await Task.sleep(for: .seconds(3))
            try await feed.send(
                #"printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"text","text":"It is **said**."}]}}' >> "#
                    + transcript,
                to: pane)
            let timeout = Task {
                try await Task.sleep(for: .seconds(30))
                found.cancel()
            }
            let said = await found.value
            timeout.cancel()
            #expect(said == "It is said.")

            // The stream's task has ended with `found`; no follower may be left on the host.
            found.cancel()
            var left = "?"
            for _ in 0..<25 {
                left = try await shell("ps -eo args | grep '[C]LAUDE_CODE_CHILD_SESSION' | grep -c \(name) || true").stdoutText
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if left == "0" { break }
                try await Task.sleep(for: .milliseconds(200))
            }
            #expect(left == "0")
            _ = try? await shell("rm -f \(transcript) ~/.claude/sessions/*.json")
        } catch {
            _ = try? await shell("zellij kill-session \(name); zellij delete-session \(name)")
            await host.close()
            throw error
        }
        _ = try? await shell("zellij kill-session \(name); zellij delete-session \(name)")
        await host.close()
    }

    /// A host that prints faster than the phone reads must wait, not fill the phone's
    /// memory (docs/security-audit.md, F11): the command blocks in its write.
    @Test func aStreamThatIsNotReadHoldsTheCommandBack() async throws {
        let knownHosts = FileManager.default.temporaryDirectory
            .appending(path: "moshammer-walk-\(UUID().uuidString)").appending(path: "known_hosts.json")
        defer { try? FileManager.default.removeItem(at: knownHosts.deletingLastPathComponent()) }
        let host = SSHWalkingHost { try await SSHConnection.connect(Probe.connection, hostKeyVerifier: Probe.verifier(knownHosts)) }
        let marker = "/tmp/moshammer-held-\(UInt32.random(in: 0..<UInt32.max))"
        let total = 48 * 1024 * 1024
        do {
            var chunks = host.stream(SSHStartupCommand("head -c \(total) /dev/zero; : > \(marker)").execString)
                .makeAsyncIterator()
            var received = try #require(try await chunks.next()).count

            // Nobody reads: all that can be on its way is a buffer and a window.
            try await Task.sleep(for: .seconds(4))
            let early = try await host.run(SSHStartupCommand("test -e \(marker); echo $?").execString)
            #expect(early.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) == "1")

            while let chunk = try await chunks.next() { received += chunk.count }
            #expect(received == total)
            let late = try await host.run(SSHStartupCommand("test -e \(marker); echo $?; rm -f \(marker)").execString)
            #expect(late.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) == "0")
        } catch {
            _ = try? await host.run(SSHStartupCommand("rm -f \(marker)").execString)
            await host.close()
            throw error
        }
        await host.close()
    }
}
