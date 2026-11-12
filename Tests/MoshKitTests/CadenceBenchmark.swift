import Foundation
import Testing
import Transport

@testable import MoshKit

/// How many of the server's frames a client shows while the remote program prints without
/// pause (ADR 0019): MoshKit with its copies of recent host states, MoshKit as it was
/// before (one state), and the stock `mosh-client`, on the same link (`tc netem`).
///
/// Measured for each client:
/// - at a decrypting relay next to it: the frames with screen content the server sent, and
///   the states the client acknowledged (what it held when it answered);
/// - at the client: when output became visible (chunks of `output`; for the stock client
///   writes to its terminal, which is a pty here).
///
/// Only test output passes here; nothing with the session key is printed.
enum CadenceBench {
    struct Workload: Sendable {
        var name: String
        /// Typed into the shell; runs for about `milliseconds`.
        var command: String
        var milliseconds: Int
    }

    static let workloads: [Workload] = [
        // Scrolling output: every frame is a screen further on.
        Workload(name: "seq flood", command: "timeout 3 seq 1 999999999", milliseconds: 3000),
        // A full-screen program that repaints in place, as fast as a busy `top` never is.
        Workload(
            name: "animation",
            command:
                "clear; perl -e '$|=1; for $i (1..300) { print \"\\e[H\"; for $r (1..22) { print \"frame $i row $r \", \"x\" x (($i+$r)%40), \"\\e[K\\r\\n\" } select(undef,undef,undef,0.01) }'",
            milliseconds: 3000),
    ]

    struct Result: Sendable {
        var client: String
        /// Frames with terminal bytes for a new state that the server sent in the window.
        var serverFrames = 0
        var serverGap = LatencyBench.Summary([])
        /// Distinct host states the client acknowledged in the window.
        var acknowledged = 0
        var updates = 0
        var updateGap = LatencyBench.Summary([])
        var statistics: MoshCore.Statistics?
        var seconds = 0.0
        /// Server frames of the whole run whose base is older than the newest state the
        /// server saw acknowledged (its throwaway number): rule S-18 says there are none.
        var framesBelowThrowaway = 0
        /// Of the frames in the window: built on the state acknowledged last, and on a
        /// newer one the server had sent meanwhile.
        var framesOnAcknowledged = 0
        var framesOnNewer = 0

        var line: String {
            let shown = self.serverFrames > 0 ? 100 * Double(self.updates) / Double(self.serverFrames) : 0
            let acked = self.serverFrames > 0 ? 100 * Double(self.acknowledged) / Double(self.serverFrames) : 0
            var text = String(
                format: "%@ server %5.1f frames/s (gap med %5.1f; base: acknowledged %d, newer %d, older %d) | acknowledged %3.0f%% | shown %5.1f/s = %3.0f%%, gap med %5.1f p95 %5.1f max %5.1f ms",
                self.client.padding(toLength: 15, withPad: " ", startingAt: 0), Double(self.serverFrames) / self.seconds,
                self.serverGap.median, self.framesOnAcknowledged, self.framesOnNewer, self.framesBelowThrowaway, min(acked, 999),
                Double(self.updates) / self.seconds, min(shown, 999), self.updateGap.median, self.updateGap.p95, self.updateGap.max)
            if let statistics = self.statistics {
                text +=
                    " | rebased \(statistics.hostDiffsRebased), continued \(statistics.hostDiffsContinued), dropped \(statistics.hostDiffsWithUnknownBase), not modelled \(statistics.hostDiffsNotModelled), held ≤ \(statistics.maxHeldScreens), base ≤ \(statistics.maxBaseLag) back"
            }
            return text
        }
    }

    /// The window that counts: the middle of the workload.
    static func window(start: Double, _ workload: Workload) -> ClosedRange<Double> {
        (start + 600)...(start + Double(workload.milliseconds) - 300)
    }

    static func analyse(
        client: String, trace: [WireTrace.Entry], updates: [Double], start: Double, workload: Workload
    ) -> Result {
        let window = self.window(start: start, workload)
        var result = Result(client: client, seconds: (window.upperBound - window.lowerBound) / 1000)
        var newest: UInt64 = 0
        var frames: [Double] = []
        var acked = Set<UInt64>()
        for entry in trace {
            guard let new = entry.new, let ack = entry.ack, let old = entry.old, let throwaway = entry.throwaway else { continue }
            if entry.toServer {
                if window.contains(entry.at), ack != TransportInstruction.shutdownNumber { acked.insert(ack) }
            } else if new != TransportInstruction.shutdownNumber {
                if old < throwaway { result.framesBelowThrowaway += 1 }
                guard new > newest else { continue }
                newest = new
                if window.contains(entry.at), !entry.host.isEmpty {
                    frames.append(entry.at)
                    if old == throwaway { result.framesOnAcknowledged += 1 } else if old > throwaway { result.framesOnNewer += 1 }
                }
            }
        }
        result.serverFrames = frames.count
        result.serverGap = LatencyBench.Summary(zip(frames.dropFirst(), frames).map { $0 - $1 })
        result.acknowledged = acked.count
        let shown = updates.filter { window.contains($0) }
        result.updates = shown.count
        result.updateGap = LatencyBench.Summary(zip(shown.dropFirst(), shown).map { $0 - $1 })
        return result
    }

    static func runMoshKit(_ workload: Workload, model: Bool, settle: Duration) async throws -> Result {
        let (endpoint, _) = try await MoshInterop.startServer()
        let trace = WireTrace(key: Array(endpoint.key))
        let relay = try await LossyRelay(
            serverHost: endpoint.host, serverPort: endpoint.port, settings: .init(loss: 0, delay: .zero),
            tap: { trace.record(toServer: $0, datagram: $1) })
        var options = MoshOptions()
        options.coreConfigForTesting = { $0.screenModel = model }
        let transport = MoshTransport(
            endpoint: MoshEndpoint(host: "127.0.0.1", port: relay.port, key: endpoint.key), options: options)
        let chunks = Locked<[Double]>([])
        let sawPrompt = Locked(false)
        let output = transport.output
        let reader = Task {
            for await chunk in output {
                let at = LatencyBench.nowMilliseconds()
                chunks.withLock { $0.append(at) }
                if chunk.contains(UInt8(ascii: "$")) { sawPrompt.withLock { $0 = true } }
            }
        }
        defer { reader.cancel() }
        do {
            try await transport.connect()
            let deadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < deadline, !sawPrompt.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(20)) }
            try await Task.sleep(for: settle)
            let start = LatencyBench.nowMilliseconds()
            try await transport.write(Data((workload.command + "\r").utf8))
            try await Task.sleep(for: .milliseconds(workload.milliseconds + 700))
            var result = self.analyse(
                client: model ? "MoshKit" : "MoshKit before", trace: trace.entries, updates: chunks.withLock { $0 }, start: start,
                workload: workload)
            result.statistics = await transport.statisticsForTesting()
            await transport.close()
            await relay.close()
            return result
        } catch {
            await transport.close()
            await relay.close()
            throw error
        }
    }

    /// The stock client as a black box in a pty; its traffic passes the same decrypting relay.
    static func runStockClient(_ workload: Workload, settle: Duration) async throws -> Result {
        let (endpoint, _) = try await MoshInterop.startServer()
        let trace = WireTrace(key: Array(endpoint.key))
        let relay = try await LossyRelay(
            serverHost: endpoint.host, serverPort: endpoint.port, settings: .init(loss: 0, delay: .zero),
            tap: { trace.record(toServer: $0, datagram: $1) })
        let script = """
            import fcntl, os, pty, select, struct, sys, termios, time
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
                            data = os.read(fd, 1 << 20)
                        except OSError:
                            return
                        if not data:
                            return
                        chunks.append(time.time())
            pump(time.time() + float(sys.argv[4]))
            start = time.time()
            os.write(fd, sys.argv[3].encode() + b"\\r")
            pump(start + float(sys.argv[5]) / 1000.0)
            os.write(fd, b"exit\\r")
            pump(time.time() + 1.5)
            print("S %.3f" % (start * 1000))
            print("U " + " ".join("%.1f" % (t * 1000 - start * 1000) for t in chunks if t >= start))
            """
        var environment = ProcessInfo.processInfo.environment
        environment["MOSH_KEY"] = endpoint.key.base64EncodedString().replacingOccurrences(of: "=", with: "")
        environment["TERM"] = "xterm-256color"
        environment["LANG"] = "C.UTF-8"
        environment["LC_ALL"] = "C.UTF-8"
        environment["MOSH_PREDICTION_DISPLAY"] = "never"
        let seconds = Double(settle.milliseconds) / 1000 + 1.5
        let arguments = [
            "/usr/bin/python3", "-I", "-c", script, "127.0.0.1", String(relay.port), workload.command, String(seconds),
            String(workload.milliseconds + 700),
        ]
        let output = try await Task.detached { try MoshInterop.run(arguments, environment: environment) }.value
        await relay.close()
        var start = 0.0
        var updates: [Double] = []
        for line in output.output.split(whereSeparator: \.isNewline) {
            let words = line.split(separator: " ").map(String.init)
            if words.count == 2, words[0] == "S", let value = Double(words[1]) { start = value }
            if words.first == "U" { updates = words.dropFirst().compactMap { Double($0) } }
        }
        guard start > 0 else { throw MoshInterop.SetupError("the stock client produced no measurements") }
        return self.analyse(
            client: "stock client", trace: trace.entries, updates: updates.map { $0 + start }, start: start, workload: workload)
    }
}

extension MoshInteropTests {
    /// Prints the cadence table for one link delay (`MOSHAMMER_BENCH_DELAYS`, default
    /// `0,20`; the numbers in `docs/mosh.md` used `0,20,60`) and checks that MoshKit shows
    /// what the server sends: nearly every frame, where the receiver with one state shows
    /// about every second one once the round trip exceeds the frame interval.
    @Test(
        .enabled(
            if: MoshInterop.enabled && MoshInterop.containerExec != nil, "needs podman/docker exec for tc netem"),
        arguments: MoshInteropTests.benchmarkDelays)
    func continuousOutputCadence(delay: Int) async throws {
        await MoshInterop.killAllServers()
        try MoshInterop.setNetem(delay > 0 ? "delay \(delay)ms" : nil)
        defer { try? MoshInterop.setNetem(nil) }
        let settle = Duration.milliseconds(1500 + 8 * delay)
        var lines = ["", "== Continuous output, netem delay \(delay) ms one way (RTT ≈ \(2 * delay) ms) =="]
        for workload in CadenceBench.workloads {
            var results: [CadenceBench.Result] = []
            do {
                results.append(try await CadenceBench.runMoshKit(workload, model: true, settle: settle))
                await MoshInterop.killAllServers()
                results.append(try await CadenceBench.runMoshKit(workload, model: false, settle: settle))
                await MoshInterop.killAllServers()
                if LatencyBench.stockClientAvailable {
                    results.append(try await CadenceBench.runStockClient(workload, settle: settle))
                }
            } catch {
                await MoshInterop.killAllServers()
                throw error
            }
            await MoshInterop.killAllServers()
            lines.append("-- \(workload.name)")
            lines += results.map(\.line)

            let ours = results[0]
            #expect(ours.serverFrames > 20, "\(workload.name): the server sent hardly anything")
            // Nearly every frame the server sent is shown (one may be cut off by the window).
            #expect(
                Double(ours.updates) >= 0.9 * Double(ours.serverFrames) - 2,
                "\(workload.name): \(ours.updates) updates for \(ours.serverFrames) frames")
            #expect(ours.statistics?.hostDiffsNotModelled == 0, "\(workload.name): a diff outside the screen model")
            #expect(ours.statistics?.hostDiffsRepainted == 0, "\(workload.name): the differ failed its own check")
            #expect((ours.statistics?.maxHeldScreens ?? 99) <= 16)
            // Rule S-18: the server never builds on a state older than the one it names
            // as acknowledged, for us or for the stock client.
            for result in results { #expect(result.framesBelowThrowaway == 0, "\(workload.name), \(result.client)") }
            // And at the server's pace, like the stock client.
            #expect(ours.updateGap.median <= ours.serverGap.median * 1.3 + 3, "\(workload.name): updates lag the frames")
            if results.count > 2 {
                let stock = results[2]
                #expect(
                    Double(ours.serverFrames) >= 0.8 * Double(stock.serverFrames),
                    "\(workload.name): the server sends us \(ours.serverFrames) frames, the stock client \(stock.serverFrames)")
            }
        }
        print(lines.joined(separator: "\n"))
    }
}
