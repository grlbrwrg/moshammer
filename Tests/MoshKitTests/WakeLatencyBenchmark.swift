import Foundation
import Testing
import Transport

@testable import MoshKit

/// How long a session needs to be back after the client was away (`docs/mosh.md`, "Waking
/// up"), against stock mosh-server in the docker test container.
///
/// The phone is modelled by a small relay in a process of its own (so that it keeps
/// running while the test process is stopped), which behaves like a NAT in front of the
/// client:
/// - every client socket (source port) gets its own source port towards the server, so the
///   server sees a rebind as a new address, as it does on a real network;
/// - a fixed delay in each direction stands for the round trip;
/// - while the client "sleeps" nothing passes in either direction (the radio is off);
/// - **dead socket**: after the wake-up nothing passes through the ports the client used
///   before (iOS reclaimed the socket, or the NAT forgot the mapping); **live socket**:
///   they still work.
///
/// Two ways to be away:
/// - **stopped** (`MOSHAMMER_WAKE_BENCH=1`, real time, 60 s by default): the test process
///   is stopped with `SIGSTOP` and continued with `SIGCONT`, which is what suspension is:
///   no thread runs, `ContinuousClock` keeps counting, timers that became due fire at once
///   afterwards. Because this freezes every test in the process, it only runs when asked
///   for, and should be run alone:
///   `MOSHAMMER_INTEROP=1 MOSHAMMER_WAKE_BENCH=1 swift test --filter wakeLatencyAfterARealSuspension`
/// - **jumped** (always, with the interop suite): the link is cut for 2 s while the client
///   runs, then the session's clock jumps by an hour. The server is then in the state it
///   has for any pause below about 40 s (rule S-16): it still sends its heartbeats and is
///   in no hurry to answer.
///
/// Measured from the wake-up, in separate runs: when the first datagram of the server
/// reaches a client that only looks (from then on the screen is known to be current), and
/// when the echo of a key typed at the wake-up is visible. The "jumped" wake-ups happen
/// 0.7 s after a heartbeat of the server, so its next one is 2.3 s away. "before" is the client without wake-up handling
/// (`MoshCore.Config.wakeHandling = false`): what `rebind()` did until 2026-11-11.
///
/// Only test input passes here; nothing with the session key is printed.
enum WakeBench {
    static let realEnabled = MoshInterop.environment["MOSHAMMER_WAKE_BENCH"] == "1"
    static let realSeconds = Int(MoshInterop.environment["MOSHAMMER_WAKE_SECONDS"] ?? "") ?? 60
    /// One way, in the relay.
    static let delayMilliseconds = Int(MoshInterop.environment["MOSHAMMER_WAKE_DELAY"] ?? "") ?? 25
    static let available = FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")

    static let relayScript = """
        import heapq, os, select, signal, socket, sys, time
        server = ("127.0.0.1", int(sys.argv[1]))
        delay = float(sys.argv[2]) / 1000.0
        down = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        down.bind(("127.0.0.1", 0))
        ups, back, dead = {}, {}, set()
        dropping = False
        queue, counter = [], 0
        mark = None
        last_server = 0.0
        first = {"c": -1.0, "s": -1.0, "f": -1.0}
        counts = {"c": 0, "s": 0}
        def note(kind):
            if mark is not None:
                if kind in counts: counts[kind] += 1
                if first[kind] < 0: first[kind] = (time.time() - mark) * 1000
        def later(fn):
            global counter
            counter += 1
            heapq.heappush(queue, (time.time() + delay, counter, fn))
        def deliver(data, client):
            if dropping or client in dead: return
            note("f")
            down.sendto(data, client)
        def forward(data, up):
            if dropping: return
            try: up.send(data)
            except OSError: pass
        def service(until):
            global last_server
            while True:
                now = time.time()
                while queue and queue[0][0] <= now:
                    heapq.heappop(queue)[2]()
                wait = until - now
                if wait <= 0: return
                if queue: wait = min(wait, max(0.0, queue[0][0] - now))
                ready, _, _ = select.select([down] + list(back.keys()), [], [], wait)
                for sock in ready:
                    if sock is down:
                        data, client = down.recvfrom(65536)
                        if dropping or client in dead: continue
                        note("c")
                        up = ups.get(client)
                        if up is None:
                            up = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                            up.connect(server)
                            ups[client] = up
                            back[up] = client
                        later(lambda data=data, up=up: forward(data, up))
                    else:
                        try: data = sock.recv(65536)
                        except OSError: continue
                        last_server = time.time()
                        if dropping or back[sock] in dead: continue
                        note("s")
                        later(lambda data=data, client=back[sock]: deliver(data, client))
        def wake(kill_old):
            global dropping, mark
            if kill_old: dead.update(ups.keys())
            dropping = False
            for key in first: first[key] = -1.0
            for key in counts: counts[key] = 0
            mark = time.time()
        print("PORT %d" % down.getsockname()[1], flush=True)
        buffer = b""
        while True:
            ready, _, _ = select.select([0], [], [], 0)
            if not ready:
                service(time.time() + 0.002)
                continue
            chunk = os.read(0, 4096)
            if not chunk: break
            buffer += chunk
            while b"\\n" in buffer:
                line, buffer = buffer.split(b"\\n", 1)
                words = line.decode().split()
                if not words: continue
                if words[0] == "DROP":
                    dropping = True
                    queue.clear()
                    print("DROPPING", flush=True)
                elif words[0] == "WAKE":
                    # 0.7 s after a heartbeat of the server: its next one is 2.3 s away, so
                    # an answer before that is an answer, not a coincidence.
                    while True:
                        since = time.time() - last_server
                        if 0.7 <= since < 0.75 or since > 3.5: break
                        service(time.time() + 0.005)
                    wake(words[1] == "dead")
                    print("WOKE %.3f" % (mark * 1000), flush=True)
                elif words[0] == "SLEEP":
                    pid = int(words[1])
                    dropping = True
                    queue.clear()
                    os.kill(pid, signal.SIGSTOP)
                    service(time.time() + float(words[2]))
                    wake(words[3] == "dead")
                    os.kill(pid, signal.SIGCONT)
                    print("WOKE %.3f" % (mark * 1000), flush=True)
                elif words[0] == "REPORT":
                    print("REPORT %.1f %.1f %.1f %d %d" % (first["c"], first["s"], first["f"], counts["c"], counts["s"]), flush=True)
                elif words[0] == "QUIT":
                    sys.exit(0)
        """

    /// The relay process and its command channel.
    final class Relay: @unchecked Sendable {
        private let process = Process()
        private let input = Pipe()
        private let output = Pipe()
        private var buffer = Data()
        private(set) var port = 0

        init(serverPort: Int) throws {
            self.process.executableURL = URL(filePath: "/usr/bin/python3")
            self.process.arguments = ["-I", "-c", WakeBench.relayScript, String(serverPort), String(WakeBench.delayMilliseconds)]
            self.process.standardInput = self.input
            self.process.standardOutput = self.output
            self.process.standardError = FileHandle.nullDevice
            try self.process.run()
            let words = try self.line()
            guard words.count == 2, words[0] == "PORT", let port = Int(words[1]) else {
                throw MoshInterop.SetupError("the relay did not start")
            }
            self.port = port
        }

        func send(_ command: String) {
            try? self.input.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8))
        }

        /// The next line of the relay, split into words. Blocks.
        func line() throws -> [String] {
            while true {
                if let newline = self.buffer.firstIndex(of: 0x0a) {
                    let text = String(decoding: self.buffer[self.buffer.startIndex..<newline], as: UTF8.self)
                    self.buffer = Data(self.buffer[self.buffer.index(after: newline)...])
                    return text.split(separator: " ").map(String.init)
                }
                let chunk = self.output.fileHandleForReading.availableData
                guard !chunk.isEmpty else { throw MoshInterop.SetupError("the relay ended") }
                self.buffer.append(chunk)
            }
        }

        /// Sends `command` and waits for the answer that starts with `reply`.
        func ask(_ command: String, reply: String) async throws -> [String] {
            self.send(command)
            return try await Task.detached {
                while true {
                    let words = try self.line()
                    if words.first == reply { return words }
                }
            }.value
        }

        func stop() {
            self.send("QUIT")
            self.process.terminate()
        }
    }

    struct Scenario: Sendable, CustomTestStringConvertible {
        /// `nil`: the link is cut for 2 s and the clock jumps; else the process is stopped.
        var stopSeconds: Int?
        var deadSocket: Bool
        var testDescription: String {
            (self.stopSeconds.map { "stopped \($0) s" } ?? "2 s cut, clock +1 h") + (self.deadSocket ? ", dead socket" : ", live socket")
        }
    }

    struct Result: Sendable {
        var scenario: String
        var mode: String
        /// Milliseconds after the wake-up; negative: never (within the observation).
        var firstClientDatagram: Double
        var firstServerDatagram: Double
        var firstDelivery: Double
        var echo: Double
        var clientDatagrams: Int
        var linkStatuses: [MoshLinkStatus]

        var line: String {
            func cell(_ value: Double) -> String { value < 0 ? "      –" : String(format: "%7.0f", value) }
            return self.scenario.padding(toLength: 36, withPad: " ", startingAt: 0) + " "
                + self.mode.padding(toLength: 7, withPad: " ", startingAt: 0)
                + cell(self.firstClientDatagram) + cell(self.firstDelivery) + cell(self.echo)
                + String(format: "%6d", self.clientDatagrams)
                + "   " + (self.linkStatuses.contains(.noContact) ? "reported no contact" : "stayed in contact")
        }
    }

    static let header =
        "scenario                             client   sends  heard   echo  sent   link (ms after the wake-up; RTT \(2 * delayMilliseconds) ms)\n"
        + "   sends: first datagram of the client (at the relay); heard: a client that only looks has a datagram of the server in hand;\n"
        + "   echo: a key typed at the wake-up is visible (a run of its own); sent: client datagrams in 3.5 s"

    /// One case: a wake-up without input, and one with a key typed at once.
    static func measure(_ scenario: Scenario, legacy: Bool, letter: String) async throws -> Result {
        var result = try await self.run(scenario, legacy: legacy, letter: nil)
        result.echo = try await self.run(scenario, legacy: legacy, letter: letter).echo
        return result
    }

    /// One wake-up: connect through the relay, go away, come back as the app does
    /// (`rebind()`), type a key.
    static func run(_ scenario: Scenario, legacy: Bool, letter: String?) async throws -> Result {
        let (endpoint, pid) = try await MoshInterop.startServer()
        let relay = try Relay(serverPort: endpoint.port)
        defer {
            relay.stop()
            if let pid { Task { _ = try? await MoshInterop.remote("kill \(pid); true") } }
        }
        let clock = JumpClock()
        var options = MoshOptions()
        options.clockForTesting = { clock.now }
        if legacy { options.coreConfigForTesting = { $0.wakeHandling = false } }
        let transport = MoshTransport(
            endpoint: MoshEndpoint(host: "127.0.0.1", port: relay.port, key: endpoint.key), options: options)
        let recorder = MoshRecorder(transport)
        try await transport.connect()
        defer { Task { await transport.close() } }
        guard await recorder.waitForPrompt() else { throw MoshInterop.SetupError("no prompt") }
        try await transport.write(Data("clear; cat >/dev/null\r".utf8))
        try await Task.sleep(for: .milliseconds(1000))
        let before = recorder.byteCount

        if let seconds = scenario.stopSeconds {
            // Asynchronous: the relay stops this process a moment after it read the line.
            relay.send("SLEEP \(ProcessInfo.processInfo.processIdentifier) \(seconds) \(scenario.deadSocket ? "dead" : "live")")
            while true {
                let start = ContinuousClock.now
                try await Task.sleep(for: .milliseconds(2))
                if ContinuousClock.now - start > .seconds(1) { break }
            }
        } else {
            _ = try await relay.ask("DROP", reply: "DROPPING")
            try await Task.sleep(for: .seconds(2))
            _ = try await relay.ask("WAKE \(scenario.deadSocket ? "dead" : "live")", reply: "WOKE")
            clock.jump(.seconds(3600))
        }
        // The app's return to the foreground, and the user's first key.
        let woke = ContinuousClock.now
        let heardBefore = await transport.statisticsForTesting()?.datagramsReceived ?? 0
        await transport.rebind()
        var echo = -1.0
        var heard = -1.0
        if let letter {
            try await transport.write(Data(letter.utf8))
            let needle = UInt8(letter.utf8.first!)
            let deadline = woke + .milliseconds(1500)
            while ContinuousClock.now < deadline, echo < 0 {
                if recorder.byteCount > before, recorder.raw.utf8.dropFirst(before).contains(needle) {
                    echo = Double((ContinuousClock.now - woke).milliseconds)
                }
                try await Task.sleep(for: .milliseconds(1))
            }
        } else {
            // Only looking: long enough for the server's next heartbeat. What counts is
            // what the client has in hand (the relay may deliver to a port that is closed).
            let deadline = woke + .milliseconds(3500)
            while ContinuousClock.now < deadline {
                if heard < 0, await transport.statisticsForTesting()?.datagramsReceived ?? 0 > heardBefore {
                    heard = Double((ContinuousClock.now - woke).milliseconds)
                }
                try await Task.sleep(for: .milliseconds(1))
            }
        }
        let report = try await relay.ask("REPORT", reply: "REPORT")
        let numbers = report.dropFirst().compactMap { Double($0) }
        guard numbers.count == 5 else { throw MoshInterop.SetupError("bad relay report") }
        return Result(
            scenario: scenario.testDescription, mode: legacy ? "before" : "now", firstClientDatagram: numbers[0],
            firstServerDatagram: numbers[1], firstDelivery: heard, echo: echo, clientDatagrams: Int(numbers[3]),
            linkStatuses: recorder.links)
    }

    /// Process death: the transport is dropped (the server lives on), and after `away`
    /// another one resumes from the snapshot. Returns milliseconds from `connect()` to
    /// its return, and to the repaint of the screen.
    static func resume(away: Duration) async throws -> (connected: Double, repainted: Double) {
        let (endpoint, pid) = try await MoshInterop.startServer()
        let relay = try Relay(serverPort: endpoint.port)
        defer {
            relay.stop()
            if let pid { Task { _ = try? await MoshInterop.remote("kill \(pid); true") } }
        }
        let target = MoshEndpoint(host: "127.0.0.1", port: relay.port, key: endpoint.key)
        let first = MoshTransport(endpoint: target)
        let firstRecorder = MoshRecorder(first)
        try await first.connect()
        guard await firstRecorder.waitForPrompt() else { throw MoshInterop.SetupError("no prompt") }
        try await first.write(Data("clear; echo wake-$((40+2))-marker\r".utf8))
        guard await firstRecorder.waitForScreen("wake-42-marker") else { throw MoshInterop.SetupError("no marker") }
        guard let snapshot = await first.detach() else { throw MoshInterop.SetupError("no snapshot") }
        try await Task.sleep(for: away)

        let start = ContinuousClock.now
        let resumed = MoshTransport.resume(from: snapshot, cols: 80, rows: 24)
        let recorder = MoshRecorder(resumed)
        try await resumed.connect()
        let connected = Double((ContinuousClock.now - start).milliseconds)
        guard await recorder.waitForScreen("wake-42-marker", timeout: .seconds(8)) else {
            await resumed.close()
            throw MoshInterop.SetupError("no repaint after the resume")
        }
        let repainted = Double((ContinuousClock.now - start).milliseconds)
        await resumed.close()
        return (connected, repainted)
    }
}

extension MoshInteropTests {
    /// The link is cut for 2 s and the clock jumps by an hour: the regime in which the
    /// server is in no hurry (it still sends heartbeats, rule S-16).
    @Test(.enabled(if: MoshInterop.enabled && WakeBench.available, "needs python3"))
    func wakeLatency() async throws {
        await MoshInterop.killAllServers()
        var lines = ["", "== Wake latency: link cut for 2 s, session clock +1 h ==", WakeBench.header]
        var now: [WakeBench.Result] = []
        var letters = LatencyBench.alphabet.makeIterator()
        for dead in [false, true] {
            let scenario = WakeBench.Scenario(stopSeconds: nil, deadSocket: dead)
            let before = try await WakeBench.measure(scenario, legacy: true, letter: letters.next() ?? "q")
            let after = try await WakeBench.measure(scenario, legacy: false, letter: letters.next() ?? "q")
            lines += [before.line, after.line]
            now.append(after)
        }
        let resumed = try await WakeBench.resume(away: .seconds(2))
        lines.append(
            String(
                format: "process death, resumed after 2 s: connect() returned after %.0f ms, screen repainted after %.0f ms",
                resumed.connected, resumed.repainted))
        print(lines.joined(separator: "\n"))
        await MoshInterop.killAllServers()

        // Generous bounds; the table is the result. One round trip is 50 ms here, the
        // server's echo acknowledgement about 60 ms, the retransmission steps 100, 200 ms.
        for result in now {
            #expect(result.firstClientDatagram >= 0 && result.firstClientDatagram < 150, "\(result.line)")
            #expect(result.firstDelivery >= 0 && result.firstDelivery < 800, "\(result.line)")
            #expect(result.echo >= 0 && result.echo < 800, "\(result.line)")
            #expect(!result.linkStatuses.contains(.noContact), "\(result.line)")
        }
        #expect(resumed.connected < 1500)
        #expect(resumed.repainted < 2500)
    }
}

/// A suite of its own: the time limit of `MoshInteropTests` (3 minutes per test) is too
/// short for a test that is stopped for a minute eight times over.
@Suite(
    .enabled(
        if: MoshInterop.enabled && WakeBench.available && WakeBench.realEnabled,
        "set MOSHAMMER_WAKE_BENCH=1 (and MOSHAMMER_INTEROP=1); run alone"),
    .serialized, .timeLimit(.minutes(20)))
struct MoshWakeInteropTests {
    /// The real thing: the process is stopped for a minute (`MOSHAMMER_WAKE_SECONDS`).
    /// Freezes all tests of the process meanwhile: run it alone (see `WakeBench`).
    @Test func wakeLatencyAfterARealSuspension() async throws {
        await MoshInterop.killAllServers()
        let seconds = WakeBench.realSeconds
        var lines = ["", "== Wake latency: process stopped for \(seconds) s (SIGSTOP/SIGCONT) ==", WakeBench.header]
        var now: [WakeBench.Result] = []
        var letters = LatencyBench.alphabet.makeIterator()
        for dead in [false, true] {
            let scenario = WakeBench.Scenario(stopSeconds: seconds, deadSocket: dead)
            let before = try await WakeBench.measure(scenario, legacy: true, letter: letters.next() ?? "q")
            let after = try await WakeBench.measure(scenario, legacy: false, letter: letters.next() ?? "q")
            lines += [before.line, after.line]
            now.append(after)
        }
        let resumed = try await WakeBench.resume(away: .seconds(seconds))
        lines.append(
            String(
                format: "process death, resumed after \(seconds) s: connect() returned after %.0f ms, screen repainted after %.0f ms",
                resumed.connected, resumed.repainted))
        print(lines.joined(separator: "\n"))
        await MoshInterop.killAllServers()
        for result in now {
            #expect(result.firstClientDatagram >= 0 && result.firstClientDatagram < 150, "\(result.line)")
            #expect(result.firstDelivery >= 0 && result.firstDelivery < 800, "\(result.line)")
            #expect(result.echo >= 0 && result.echo < 800, "\(result.line)")
            #expect(!result.linkStatuses.contains(.noContact), "\(result.line)")
        }
        #expect(resumed.connected < 1500)
        #expect(resumed.repainted < 2500)
    }
}
