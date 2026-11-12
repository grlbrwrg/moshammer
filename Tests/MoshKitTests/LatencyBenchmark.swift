import Foundation
import Testing
import Transport

@testable import MoshKit

/// Keystroke → echo latency of SSH, MoshKit and the stock `mosh-client` against the docker
/// test server, on the same link (`tc netem` inside the container).
///
/// What is measured, per keystroke typed into `cat` (the kernel echoes it):
/// - **visible**: from `write` of the byte to the first output chunk that contains it. For
///   the stock client: from the write into its pty to its pty output.
/// - On the wire (Mosh only, at a decrypting relay next to the client): **send** (write →
///   the datagram that carries the key), **net** (that datagram → the server's datagram with
///   the echo) and **show** (echo datagram → visible).
///
/// Only test input ever passes here; nothing with the session key is printed.
enum LatencyBench {
    /// Letters that are not final bytes of the escape sequences a repaint uses.
    static let alphabet = Array("abefgijknopqstuvwxyz").map(String.init)

    struct Step: Sendable {
        /// Milliseconds after the start of the schedule.
        var at: Int
        var text: String
        /// `nil`: not a measured keystroke.
        var phase: String?
    }

    static let phases = ["300ms", "80ms", "15ms", "burst", "idle"]
    static let floodMilliseconds = 3000

    /// The typing script. Returns the steps and when the output flood starts.
    static func schedule() -> (steps: [Step], floodAt: Int, end: Int) {
        var steps: [Step] = [Step(at: 0, text: "clear; cat >/dev/null\r", phase: nil)]
        var letter = 0
        func next() -> String {
            defer { letter += 1 }
            return self.alphabet[letter % self.alphabet.count]
        }
        var at = 1200
        for _ in 0..<20 {
            steps.append(Step(at: at, text: next(), phase: "300ms"))
            at += 300
        }
        steps.append(Step(at: at, text: "\r", phase: nil))
        at += 400
        for _ in 0..<40 {
            steps.append(Step(at: at, text: next(), phase: "80ms"))
            at += 80
        }
        steps.append(Step(at: at + 100, text: "\r", phase: nil))
        at += 600
        // Rolling keys, faster than the 20 ms minimum send interval allows one by one.
        for _ in 0..<30 {
            steps.append(Step(at: at, text: next(), phase: "15ms"))
            at += 15
        }
        steps.append(Step(at: at + 100, text: "\r", phase: nil))
        at += 600
        for _ in 0..<3 {
            for _ in 0..<8 { steps.append(Step(at: at, text: next(), phase: "burst")) }
            at += 600
        }
        steps.append(Step(at: at, text: "\r", phase: nil))
        // Longer than the 3 s heartbeat: the first key after real idleness.
        for _ in 0..<3 {
            at += 3500
            steps.append(Step(at: at, text: next(), phase: "idle"))
        }
        at += 800
        steps.append(Step(at: at, text: "\u{3}", phase: nil))
        at += 500
        let floodAt = at
        steps.append(
            Step(
                at: at,
                text: "timeout \(self.floodMilliseconds / 1000) seq 1 999999999\r",
                phase: nil))
        at += self.floodMilliseconds + 700
        return (steps, floodAt, at)
    }

    static func nowMilliseconds() -> Double { Date().timeIntervalSince1970 * 1000 }

    struct Key: Sendable {
        var phase: String
        var text: String
        var typedAt: Double
        var seenAt: Double?
    }

    struct Run: Sendable {
        var name: String
        var keys: [Key]
        /// Wall clock at step 0.
        var base: Double
        /// When output became visible (chunks of `output`, or of the stock client's pty).
        var updates: [Double] = []
        var trace: [WireTrace.Entry] = []
        /// Chunks of output, after step 0, that turn underlining on (`ESC [ … 4 … m`):
        /// how a client marks characters the server has not confirmed.
        var underlinedUpdates = 0
    }

    /// Whether terminal output selects a rendition with underline.
    static func turnsUnderlineOn(_ bytes: [UInt8]) -> Bool {
        var index = 0
        while index + 2 < bytes.count {
            guard bytes[index] == 0x1b, bytes[index + 1] == 0x5b else {
                index += 1
                continue
            }
            var end = index + 2
            while end < bytes.count, bytes[end] == 0x3b || (0x30...0x39).contains(bytes[end]) { end += 1 }
            if end < bytes.count, bytes[end] == 0x6d {
                let parameters = bytes[(index + 2)..<end].split(separator: 0x3b, omittingEmptySubsequences: false)
                    .map { String(decoding: $0, as: UTF8.self) }
                var position = 0
                while position < parameters.count {
                    if parameters[position] == "4" { return true }
                    // A color that follows 38 or 48 is not a rendition of its own.
                    if parameters[position] == "38" || parameters[position] == "48", position + 1 < parameters.count {
                        position += parameters[position + 1] == "5" ? 2 : (parameters[position + 1] == "2" ? 4 : 0)
                    }
                    position += 1
                }
            }
            index = end
        }
        return false
    }

    // MARK: Statistics

    struct Summary: Sendable {
        var count = 0
        var missing = 0
        var min = 0.0
        var median = 0.0
        var p95 = 0.0
        var max = 0.0

        init(_ values: [Double], missing: Int = 0) {
            let sorted = values.sorted()
            self.count = sorted.count
            self.missing = missing
            guard !sorted.isEmpty else { return }
            func rank(_ p: Double) -> Double { sorted[Swift.min(sorted.count - 1, Int((p * Double(sorted.count)).rounded(.up)) - 1)] }
            self.min = sorted[0]
            self.median = rank(0.5)
            self.p95 = rank(0.95)
            self.max = sorted[sorted.count - 1]
        }

        var text: String {
            guard self.count > 0 else { return "      -      -      -      -" }
            let cells = [self.min, self.median, self.p95, self.max].map { String(format: "%6.1f", $0) }
            return cells.joined(separator: " ") + (self.missing > 0 ? " (\(self.missing) lost)" : "")
        }
    }

    static func visible(_ run: Run, phase: String) -> Summary {
        let keys = run.keys.filter { $0.phase == phase }
        return Summary(keys.compactMap { key in key.seenAt.map { $0 - key.typedAt } }, missing: keys.filter { $0.seenAt == nil }.count)
    }

    /// Where the time goes for a Mosh run: write → key datagram → echo datagram → visible.
    static func breakdown(_ run: Run, phase: String) -> (send: Summary, net: Summary, show: Summary) {
        var send: [Double] = []
        var net: [Double] = []
        var show: [Double] = []
        for key in run.keys where key.phase == phase {
            let known = Set(run.trace.filter { $0.toServer && $0.at < key.typedAt - 0.5 }.compactMap(\.new))
            guard
                let departure = run.trace.first(where: {
                    $0.toServer && $0.at >= key.typedAt - 0.5 && !$0.keys.isEmpty && $0.new.map { !known.contains($0) } == true
                }),
                let echo = run.trace.first(where: {
                    !$0.toServer && $0.at >= departure.at && $0.host.contains(key.text.utf8.first!)
                })
            else { continue }
            send.append(departure.at - key.typedAt)
            net.append(echo.at - departure.at)
            if let seen = key.seenAt { show.append(seen - echo.at) }
        }
        return (Summary(send), Summary(net), Summary(show))
    }

    struct WireFacts: Sendable {
        /// Gaps between the server's frames while the remote program floods the screen.
        var floodFrameGap = Summary([])
        var floodFrames = 0
        /// Of those, frames whose base is not the newest state the server had sent before.
        var floodFramesOnOlderBase = 0
        var clientDatagrams = 0
        var clientDatagramsWithReply = 0
        /// (timestamp reply − the server timestamp it answers) − the time it was held,
        /// both seen at the relay: 0 when the client corrects exactly.
        var replyError = Summary([])
        var serverDatagrams = 0
    }

    static func wireFacts(_ run: Run, floodAt: Int) -> WireFacts {
        var facts = WireFacts()
        let from = run.base + Double(floodAt) + 500
        let to = run.base + Double(floodAt + self.floodMilliseconds) - 200
        var held: UInt64?
        var last: Double?
        var gaps: [Double] = []
        var errors: [Double] = []
        var newestFromServer: WireTrace.Entry?
        for entry in run.trace {
            if entry.toServer {
                facts.clientDatagrams += 1
                if entry.reply != MoshPacket.noTimestampReply, let server = newestFromServer {
                    facts.clientDatagramsWithReply += 1
                    let correction = Double(entry.reply &- server.timestamp)
                    errors.append(correction - (entry.at - server.at))
                }
                continue
            }
            facts.serverDatagrams += 1
            if newestFromServer.map({ entry.sequence > $0.sequence }) ?? true { newestFromServer = entry }
            guard let new = entry.new, let old = entry.old else { continue }
            let inFlood = entry.at >= from && entry.at <= to && !entry.host.isEmpty
            if inFlood, let held, old != held { facts.floodFramesOnOlderBase += 1 }
            held = max(held ?? 0, new)
            if inFlood {
                facts.floodFrames += 1
                if let last { gaps.append(entry.at - last) }
                last = entry.at
            }
        }
        facts.floodFrameGap = Summary(gaps)
        facts.replyError = Summary(errors)
        return facts
    }

    // MARK: Driving a transport

    /// Types the schedule into `transport` and records when each key became visible.
    static func drive(_ transport: any TerminalTransport, name: String, settle: Duration) async throws -> Run {
        let chunks = Locked<[(at: Double, bytes: [UInt8])]>([])
        let output = transport.output
        let reader = Task {
            for await chunk in output {
                let at = self.nowMilliseconds()
                chunks.withLock { $0.append((at, Array(chunk))) }
            }
        }
        defer { reader.cancel() }
        try await transport.connect()
        // The prompt, then quiet.
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline, !chunks.withLock({ $0.contains { $0.bytes.contains(UInt8(ascii: "$")) } }) {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: settle)

        let (steps, _, end) = self.schedule()
        let clock = ContinuousClock()
        let start = clock.now
        let base = self.nowMilliseconds()
        var keys: [Key] = []
        for step in steps {
            let due = start + .milliseconds(step.at)
            if clock.now < due { try await clock.sleep(until: due, tolerance: .zero) }
            let typedAt = self.nowMilliseconds()
            try await transport.write(Data(step.text.utf8))
            if let phase = step.phase { keys.append(Key(phase: phase, text: step.text, typedAt: typedAt)) }
        }
        try await clock.sleep(until: start + .milliseconds(end), tolerance: .zero)
        let seen = chunks.withLock { $0 }
        for index in keys.indices {
            let byte = keys[index].text.utf8.first!
            keys[index].seenAt = seen.first { $0.at >= keys[index].typedAt && $0.bytes.contains(byte) }?.at
        }
        var run = Run(name: name, keys: keys, base: base, updates: seen.map(\.at))
        run.underlinedUpdates = seen.filter { $0.at >= base && self.turnsUnderlineOn($0.bytes) }.count
        return run
    }

    /// Screen updates that became visible while the remote program flooded the screen.
    static func floodUpdates(_ run: Run, floodAt: Int) -> (count: Int, gap: Summary) {
        let from = run.base + Double(floodAt) + 500
        let to = run.base + Double(floodAt + self.floodMilliseconds) - 200
        let times = run.updates.filter { $0 >= from && $0 <= to }
        return (times.count, Summary(zip(times.dropFirst(), times).map { $0 - $1 }))
    }

    static func runSSH(settle: Duration) async throws -> Run {
        let transport = SSHTransport(connection: try MoshInterop.sshConfig(), hostKeyVerifier: MoshInterop.verifier())
        do {
            let run = try await self.drive(transport, name: "SSH", settle: settle)
            await transport.close()
            return run
        } catch {
            await transport.close()
            throw error
        }
    }

    /// Without local echo prediction unless `prediction` says otherwise: this benchmark
    /// is about the server's echo. `predictionDisplayLatency` measures the guesses.
    static func runMoshKit(settle: Duration, prediction: MoshPrediction = .never, name: String = "MoshKit") async throws -> Run {
        let (endpoint, _) = try await MoshInterop.startServer()
        let trace = WireTrace(key: Array(endpoint.key))
        let relay = try await LossyRelay(
            serverHost: endpoint.host, serverPort: endpoint.port, settings: .init(loss: 0, delay: .zero),
            tap: { trace.record(toServer: $0, datagram: $1) })
        let transport = MoshTransport(
            endpoint: MoshEndpoint(host: "127.0.0.1", port: relay.port, key: endpoint.key),
            options: MoshOptions(prediction: prediction))
        do {
            var run = try await self.drive(transport, name: name, settle: settle)
            run.trace = trace.entries
            await transport.close()
            await relay.close()
            return run
        } catch {
            await transport.close()
            await relay.close()
            throw error
        }
    }

    static let stockClientAvailable =
        FileManager.default.isExecutableFile(atPath: "/usr/bin/mosh-client")
        && FileManager.default.isExecutableFile(atPath: "/usr/bin/python3")

    /// The stock client as a black box in a pty, typing the same schedule; its traffic passes
    /// the same decrypting relay. Prediction display is off unless `prediction` says
    /// otherwise (`MOSH_PREDICTION_DISPLAY`, `mosh(1)`), and irrelevant on the wire.
    static func runStockClient(settle: Duration, prediction: String = "never", name: String = "stock client") async throws -> Run {
        let (endpoint, _) = try await MoshInterop.startServer()
        let trace = WireTrace(key: Array(endpoint.key))
        let relay = try await LossyRelay(
            serverHost: endpoint.host, serverPort: endpoint.port, settings: .init(loss: 0, delay: .zero),
            tap: { trace.record(toServer: $0, datagram: $1) })
        let script = """
            import fcntl, json, os, pty, select, struct, sys, termios, time
            steps = json.loads(sys.argv[3])
            pid, fd = pty.fork()
            if pid == 0:
                os.execv("/usr/bin/mosh-client", ["mosh-client", sys.argv[1], sys.argv[2]])
            fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
            chunks = []
            def pump(until):
                while True:
                    left = until - time.time()
                    if left <= 0:
                        return
                    ready, _, _ = select.select([fd], [], [], left)
                    if ready:
                        try:
                            data = os.read(fd, 65536)
                        except OSError:
                            return
                        if not data:
                            return
                        chunks.append((time.time(), data))
            pump(time.time() + float(sys.argv[4]))
            base = time.time()
            typed = []
            for at, text, phase in steps:
                pump(base + at / 1000.0)
                now = time.time()
                os.write(fd, text.encode())
                typed.append((phase, text, now))
            pump(base + float(sys.argv[5]) / 1000.0)
            os.write(fd, b"exit\\r")
            pump(time.time() + 1.5)
            print("B %.3f" % (base * 1000))
            print("U " + " ".join("%.1f" % (t * 1000 - base * 1000) for t, data in chunks if t >= base))
            import re
            def underlines(data):
                for match in re.finditer(rb"\\x1b\\[([0-9;]*)m", data):
                    parameters = match.group(1).split(b";")
                    position = 0
                    while position < len(parameters):
                        if parameters[position] == b"4":
                            return True
                        if parameters[position] in (b"38", b"48") and position + 1 < len(parameters):
                            position += 2 if parameters[position + 1] == b"5" else (4 if parameters[position + 1] == b"2" else 0)
                        position += 1
                return False
            print("L %d" % sum(1 for t, data in chunks if t >= base and underlines(data)))
            for phase, text, at in typed:
                if phase:
                    seen = next((t for t, data in chunks if t >= at and text.encode() in data), None)
                    print("K %s %s %.3f %.3f" % (phase, text, at * 1000, seen * 1000 if seen else -1))
            """
        let (steps, _, end) = self.schedule()
        let encodedSteps = try JSONSerialization.data(
            withJSONObject: steps.map { [$0.at, $0.text, $0.phase ?? ""] as [Any] })
        var environment = ProcessInfo.processInfo.environment
        environment["MOSH_KEY"] = endpoint.key.base64EncodedString().replacingOccurrences(of: "=", with: "")
        environment["TERM"] = "xterm-256color"
        environment["LANG"] = "C.UTF-8"
        environment["LC_ALL"] = "C.UTF-8"
        environment["MOSH_PREDICTION_DISPLAY"] = prediction
        let seconds = Double(settle.milliseconds) / 1000 + 1.5
        let arguments = [
            "/usr/bin/python3", "-I", "-c", script, "127.0.0.1", String(relay.port),
            String(decoding: encodedSteps, as: UTF8.self), String(seconds), String(end),
        ]
        let result = try await Task.detached { try MoshInterop.run(arguments, environment: environment) }.value
        await relay.close()
        var run = Run(name: name, keys: [], base: 0, trace: trace.entries)
        for line in result.output.split(whereSeparator: \.isNewline) {
            let words = line.split(separator: " ").map(String.init)
            if words.count == 2, words[0] == "B", let base = Double(words[1]) { run.base = base }
            if words.first == "U" { run.updates = words.dropFirst().compactMap { Double($0) }.map { $0 + run.base } }
            if words.count == 2, words[0] == "L", let count = Int(words[1]) { run.underlinedUpdates = count }
            guard words.count == 5, words[0] == "K", let typedAt = Double(words[3]), let seenAt = Double(words[4]) else { continue }
            run.keys.append(Key(phase: words[1], text: words[2], typedAt: typedAt, seenAt: seenAt < 0 ? nil : seenAt))
        }
        guard !run.keys.isEmpty else { throw MoshInterop.SetupError("the stock client produced no measurements") }
        return run
    }

    // MARK: Report

    static func report(delay: Int, runs: [Run]) -> String {
        let (_, floodAt, _) = self.schedule()
        var lines: [String] = []
        lines.append("")
        lines.append("== Keystroke → echo latency, netem delay \(delay) ms one way (RTT ≈ \(2 * delay) ms), milliseconds ==")
        lines.append("phase   transport          min    med    p95    max")
        for phase in self.phases {
            for run in runs {
                let name = run.name.padding(toLength: 14, withPad: " ", startingAt: 0)
                lines.append("\(phase.padding(toLength: 7, withPad: " ", startingAt: 0)) \(name) \(self.visible(run, phase: phase).text)")
            }
        }
        lines.append("-- where the time goes (median / max): write→key datagram, key datagram→echo datagram, echo datagram→visible")
        for phase in self.phases {
            for run in runs where !run.trace.isEmpty {
                let parts = self.breakdown(run, phase: phase)
                let cells = [parts.send, parts.net, parts.show].map { String(format: "%5.1f /%6.1f", $0.median, $0.max) }
                let name = run.name.padding(toLength: 14, withPad: " ", startingAt: 0)
                lines.append("\(phase.padding(toLength: 7, withPad: " ", startingAt: 0)) \(name) \(cells.joined(separator: "   "))")
            }
        }
        lines.append("-- screen updates that became visible while `seq` floods the screen")
        for run in runs {
            let flood = self.floodUpdates(run, floodAt: floodAt)
            lines.append(
                String(
                    format: "%@ %d updates, gap med %.1f / p95 %.1f / max %.1f ms",
                    run.name.padding(toLength: 14, withPad: " ", startingAt: 0), flood.count, flood.gap.median, flood.gap.p95,
                    flood.gap.max))
        }
        lines.append("-- wire facts")
        for run in runs where !run.trace.isEmpty {
            let facts = self.wireFacts(run, floodAt: floodAt)
            lines.append(
                "\(run.name): client datagrams \(facts.clientDatagrams) (\(facts.clientDatagramsWithReply) with a timestamp reply), "
                    + "server datagrams \(facts.serverDatagrams)")
            lines.append(
                String(
                    format: "  timestamp reply error (reply − server timestamp − hold time): med %.1f, min %.1f, max %.1f ms",
                    facts.replyError.median, facts.replyError.min, facts.replyError.max))
            lines.append(
                String(
                    format: "  server frames during the flood: %d, gap med %.1f / p95 %.1f / max %.1f ms; built on an older state than the one sent before: %d",
                    facts.floodFrames, facts.floodFrameGap.median, facts.floodFrameGap.p95, facts.floodFrameGap.max,
                    facts.floodFramesOnOlderBase))
        }
        if let phase = MoshInterop.environment["MOSHAMMER_BENCH_TRACE"] {
            for run in runs where !run.trace.isEmpty { lines.append(self.traceDump(run, phase: phase)) }
        }
        return lines.joined(separator: "\n")
    }

    /// Datagram metadata around the keys of one phase (`MOSHAMMER_BENCH_TRACE=80ms`): times,
    /// numbers and sizes only.
    static func traceDump(_ run: Run, phase: String) -> String {
        let keys = run.keys.filter { $0.phase == phase }
        guard let first = keys.first?.typedAt, let last = keys.last?.typedAt else { return "" }
        var lines = ["-- trace of \(run.name), phase \(phase) (ms after its first key)"]
        var events: [(at: Double, text: String)] = []
        for key in keys {
            events.append((key.typedAt, "KEY typed" + (key.seenAt.map { String(format: ", visible after %.1f", $0 - key.typedAt) } ?? ", never visible")))
        }
        for entry in run.trace where entry.at >= first - 200 && entry.at <= last + 600 {
            let numbers = entry.new == nil ? "fragment" : "old \(entry.old! % 100000) new \(entry.new! % 100000) ack \(entry.ack! % 100000)"
            let reply = entry.reply == MoshPacket.noTimestampReply ? "-" : String(entry.reply)
            let size = entry.toServer ? "keys \(entry.keys.count)" : "host \(entry.host.count)"
            events.append((entry.at, "\(entry.toServer ? "C→S" : "S→C") ts \(entry.timestamp) reply \(reply) \(numbers) \(size)"))
        }
        for event in events.sorted(by: { $0.at < $1.at }) {
            lines.append(String(format: "%8.1f  %@", event.at - first, event.text))
        }
        return lines.joined(separator: "\n")
    }
}

/// Decrypts and decodes the datagrams of one session at a relay, for timing analysis.
final class WireTrace: Sendable {
    struct Entry: Sendable {
        /// Wall clock, milliseconds.
        var at: Double
        var toServer: Bool
        var sequence: UInt64
        var timestamp: UInt16
        var reply: UInt16
        /// `nil` for a fragment that did not complete an instruction.
        var old: UInt64?
        var new: UInt64?
        var ack: UInt64?
        var throwaway: UInt64?
        /// Client instruction: all key bytes after the acknowledged state.
        var keys: [UInt8] = []
        /// Server instruction: terminal bytes of the diff.
        var host: [UInt8] = []
    }

    private struct State {
        var entries: [Entry] = []
        var toServer = FragmentAssembler()
        var toClient = FragmentAssembler()
        var codec: DatagramCodec?
    }

    private let state: Locked<State>

    init(key: [UInt8]) {
        var state = State()
        state.codec = try? DatagramCodec(key: key)
        self.state = Locked(state)
    }

    var entries: [Entry] { self.state.withLock { $0.entries } }

    func record(toServer: Bool, datagram: [UInt8]) {
        let at = LatencyBench.nowMilliseconds()
        self.state.withLock { state in
            guard let packet = try? state.codec?.open(datagram, from: toServer ? .toServer : .toClient) else { return }
            var entry = Entry(
                at: at, toServer: toServer, sequence: packet.sequence, timestamp: packet.timestamp,
                reply: packet.timestampReply)
            if let fragment = Fragment(decoding: packet.payload),
                let compressed = toServer ? state.toServer.add(fragment) : state.toClient.add(fragment),
                let raw = try? Zlib.decompress(compressed, maxOutput: 16 << 20),
                let instruction = try? TransportInstruction(decoding: raw)
            {
                entry.old = instruction.oldNumber
                entry.new = instruction.newNumber
                entry.ack = instruction.ackNumber
                entry.throwaway = instruction.throwawayNumber
                if toServer {
                    if let message = try? UserMessage(decoding: instruction.diff) {
                        for case .keys(let bytes) in message.actions { entry.keys += bytes }
                    }
                } else if let message = try? HostMessage(decoding: instruction.diff) {
                    for case .hostBytes(let bytes) in message.operations { entry.host += bytes }
                }
            }
            state.entries.append(entry)
        }
    }
}

extension MoshInteropTests {
    static let benchmarkDelays: [Int] = {
        let text = MoshInterop.environment["MOSHAMMER_BENCH_DELAYS"] ?? "0,20"
        return text.split(separator: ",").compactMap { Int($0) }
    }()

    /// Prints the latency table for one link delay and checks generous bounds: Mosh without
    /// prediction must stay close to SSH and to the stock client on the same link.
    /// `MOSHAMMER_BENCH_DELAYS=0,20,60` selects the one-way delays (default `0,20`).
    @Test(
        .enabled(
            if: MoshInterop.enabled && MoshInterop.containerExec != nil, "needs podman/docker exec for tc netem"),
        arguments: MoshInteropTests.benchmarkDelays)
    func keystrokeEchoLatency(delay: Int) async throws {
        await MoshInterop.killAllServers()
        try MoshInterop.setNetem(delay > 0 ? "delay \(delay)ms" : nil)
        defer { try? MoshInterop.setNetem(nil) }
        let settle = Duration.milliseconds(1500 + 8 * delay)
        var runs: [LatencyBench.Run] = []
        do {
            runs.append(try await LatencyBench.runSSH(settle: settle))
            runs.append(try await LatencyBench.runMoshKit(settle: settle))
            await MoshInterop.killAllServers()
            if LatencyBench.stockClientAvailable {
                runs.append(try await LatencyBench.runStockClient(settle: settle))
            }
        } catch {
            await MoshInterop.killAllServers()
            throw error
        }
        await MoshInterop.killAllServers()
        print(LatencyBench.report(delay: delay, runs: runs))

        // Generous bounds; the table above is the result. Without prediction a Mosh echo
        // takes the round trip plus the server's collection interval (about 10 ms).
        let ssh = runs[0]
        let mosh = runs[1]
        let stock = runs.count > 2 ? runs[2] : nil
        for phase in LatencyBench.phases {
            let ours = LatencyBench.visible(mosh, phase: phase)
            #expect(ours.missing == 0, "\(phase): keys without an echo")
            // Rolling keys are batched by the send interval, half a round trip.
            let slack = phase == "15ms" ? 60.0 + Double(delay) : 30.0
            #expect(
                ours.median <= LatencyBench.visible(ssh, phase: phase).median + slack + 10,
                "\(phase): Mosh median \(ours.median) ms against SSH")
            if let stock {
                #expect(
                    ours.median <= LatencyBench.visible(stock, phase: phase).median + slack,
                    "\(phase): Mosh median \(ours.median) ms against the stock client")
            }
        }
        // A key typed while idle leaves at once, also right after an acknowledgement.
        for phase in ["300ms", "80ms", "idle"] {
            #expect(LatencyBench.breakdown(mosh, phase: phase).send.max <= 15, "\(phase): key held back")
        }
        #expect(LatencyBench.visible(mosh, phase: "300ms").p95 <= LatencyBench.visible(ssh, phase: "300ms").median + 60)
    }
}
