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

    func frame(_ pane: String, _ rows: [String], initial: Bool = false) {
        let object: [String: Any] = ["event": "pane_update", "pane_id": pane, "viewport": rows, "is_initial": initial]
        let line = try! JSONSerialization.data(withJSONObject: object) + Data("\n".utf8)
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

    @Test func framesBecomeEventsPerPane() async {
        let host = FakeWalkingHost()
        let feed = WalkingFeed(host: host, session: "work", panes: ["terminal_1", "terminal_2"], now: { 0 })
        var events = feed.events().makeAsyncIterator()
        await host.waitForStream(1)
        #expect(host.streamCommands.first?.contains("subscribe") == true)
        #expect(host.streamCommands.first?.contains("terminal_2") == true)

        host.frame("terminal_1", ["<<say", "Old.", "say>>", "❯ "], initial: true)
        host.frame("terminal_2", ["❯ "], initial: true)
        host.raw("a greeting that is not JSON\n")
        host.frame("terminal_9", ["<<say", "Not ours.", "say>>"])
        host.frame("terminal_2", ["✻ Herding…", "❯ "])
        host.frame("terminal_2", ["<<say", "The tests", "pass.", "say>>", "❯ "])
        host.frame("terminal_1", [" Do you want to proceed?", " ❯ 1. Yes"])
        host.raw(#"{"event":"pane_closed","pane_id":"terminal_1"}"# + "\n")
        #expect(await next(&events, 8) == [
            .activity(pane: "terminal_1", .idle),
            .activity(pane: "terminal_2", .idle),
            .activity(pane: "terminal_2", .working),
            .activity(pane: "terminal_2", .idle),
            .pane("terminal_2", .summary("The tests pass.")),
            .activity(pane: "terminal_1", .askingPermission),
            .pane("terminal_1", .askingPermission),
            .paneClosed("terminal_1"),
        ])
        #expect(await feed.lastSummary(of: "terminal_1") == "Old.")
        #expect(await feed.lastSummary(of: "terminal_2") == "The tests pass.")
    }

    @Test func aLostStreamIsStartedAgainAndTheScreenThenIsOld() async {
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
        host.frame("terminal_1", ["❯ "], initial: true)
        host.frame("terminal_1", ["<<say", "One.", "say>>"])
        #expect(await next(&events, 2) == [.activity(pane: "terminal_1", .idle), .pane("terminal_1", .summary("One."))])

        host.fail()
        await host.waitForStream(2)
        // No frame yet: the next attempt fails too, and is not announced again.
        host.fail()
        await host.waitForStream(3)
        // While we were away the agent wrote another summary. It is on screen, not read.
        host.frame("terminal_1", ["<<say", "One.", "say>>", "<<say", "Two.", "say>>"], initial: true)
        host.frame("terminal_1", ["<<say", "One.", "say>>", "<<say", "Two.", "say>>", "<<say", "Three.", "say>>"])
        #expect(await next(&events, 3) == [.interrupted, .resumed, .pane("terminal_1", .summary("Three."))])
        #expect(slept.withLock { $0 } == [.seconds(1), .seconds(2)])
        #expect(await feed.lastSummary(of: "terminal_1") == "Three.")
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
        host.frame("terminal_1", ["❯ "], initial: true)
        #expect(await next(&events, 3) == [.unreachable, .resumed, .activity(pane: "terminal_1", .idle)])
        host.fail()
        #expect(await next(&events, 1) == [.interrupted])
    }

    @Test func pausesGrowToHalfAMinute() {
        #expect((0...7).map(WalkingFeed.retryDelay) == [1, 2, 4, 8, 16, 30, 30, 30].map(Duration.seconds))
    }

    @Test func workThatEndsSilentlyIsReportedByTheTicker() async {
        let host = FakeWalkingHost()
        let clock = Mutex(0.0)
        let feed = WalkingFeed(
            host: host, session: "work", panes: ["terminal_1"], now: { clock.withLock { $0 } },
            sleep: { _ in try await Task.sleep(for: .milliseconds(10)) })
        var events = feed.events().makeAsyncIterator()
        await host.waitForStream(1)
        host.frame("terminal_1", ["❯ "], initial: true)
        host.frame("terminal_1", ["✻ Herding…"])
        host.frame("terminal_1", ["❯ "])
        #expect(await next(&events, 3) == [
            .activity(pane: "terminal_1", .idle), .activity(pane: "terminal_1", .working), .activity(pane: "terminal_1", .idle),
        ])
        clock.withLock { $0 = 10 }
        #expect(await next(&events, 1) == [.pane("terminal_1", .finishedSilently)])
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

            let feed = WalkingFeed(host: host, session: name, panes: [pane])
            let found = Task { () -> String? in
                for await event in feed.events() {
                    if case .pane(_, .summary(let text)) = event { return text }
                }
                return nil
            }
            // Let the first frame arrive: what is on screen before it is old.
            try await Task.sleep(for: .seconds(2))
            // The shell's echo of this line has no bare marker row; its output has.
            try await feed.send(#"printf '%s\n' '<<say' "It's \$HOME, said" 'and done.' 'say>>'"#, to: pane)
            let timeout = Task {
                try await Task.sleep(for: .seconds(30))
                found.cancel()
            }
            let summary = await found.value
            timeout.cancel()
            #expect(summary == "It's $HOME, said and done.")

            // The stream's task has ended with `found`; no subscriber may be left on the host.
            found.cancel()
            var left = "?"
            for _ in 0..<25 {
                left = try await shell("ps -eo args | grep '[s]ubscribe' | grep -c \(name) || true").stdoutText
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if left == "0" { break }
                try await Task.sleep(for: .milliseconds(200))
            }
            #expect(left == "0")
        } catch {
            _ = try? await shell("zellij kill-session \(name); zellij delete-session \(name)")
            await host.close()
            throw error
        }
        _ = try? await shell("zellij kill-session \(name); zellij delete-session \(name)")
        await host.close()
    }
}
