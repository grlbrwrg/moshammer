import Foundation
import KeyStore
import Synchronization
import TerminalCore
import Testing
import Transport

@testable import SessionKit

/// "ssh wake latency": how fast an SSH session with Zellij is usable again after the app
/// was suspended, through `SessionRuntime` with real `SSHTransport`s, against the docker test
/// server. The phone's network is `TCPRelay`; the time away is a jump of the runtime's clock.
///
/// Cases, applied to the connection that was open "while suspended":
/// - **alive**: it still works (a short pause, or a NAT that kept the flow).
/// - **reset**: the next bytes from the client are answered with a reset (server or NAT
///   forgot the connection and says so).
/// - **silent**: everything is dropped (a NAT forgot the flow; what a phone usually sees).
///
/// Delay is `tc netem` inside the container (one way, so RTT = 2 × delay). Prints a table per
/// policy: the old behaviour ("before") and the current one ("after").
///
/// `MOSHAMMER_INTEROP=1`, the docker server, and `podman`/`docker exec` for netem.
@Suite(
    .enabled(if: ProcessInfo.processInfo.environment["MOSHAMMER_INTEROP"] == "1"), .serialized,
    .timeLimit(.minutes(40)))
struct SSHWakeLatencyBenchmark {
    enum Case: String, CaseIterable, Sendable {
        case alive, reset, silent
    }

    /// The runtime's clock: real time plus a jump that stands for the time suspended.
    final class JumpClock: Sendable {
        private let offset = Mutex(Duration.zero)
        func now() -> ContinuousClock.Instant { ContinuousClock.now + offset.withLock { $0 } }
        func jump(by duration: Duration) { offset.withLock { $0 += duration } }
    }

    /// What happened during one wake-up, in real time.
    final class Timeline: Sendable {
        private let events = Mutex<[(String, ContinuousClock.Instant)]>([])

        func note(_ name: String, at time: ContinuousClock.Instant = .now) {
            events.withLock { $0.append((name, time)) }
        }

        /// Milliseconds from `start` to the first event called `name` at or after `start`.
        func first(_ name: String, after start: ContinuousClock.Instant) -> Double? {
            events.withLock { events in
                events.first { $0.0 == name && $0.1 >= start }.map { Self.ms($0.1 - start) }
            }
        }

        /// The output chunks after `start`: milliseconds and bytes.
        func chunks(after start: ContinuousClock.Instant) -> [(Double, Int)] {
            events.withLock { events in
                events.compactMap { name, time in
                    guard time >= start, name.hasPrefix("chunk:"), let bytes = Int(name.dropFirst(6)) else {
                        return nil
                    }
                    return (Self.ms(time - start), bytes)
                }
            }
        }

        static func ms(_ duration: Duration) -> Double {
            let (seconds, attoseconds) = duration.components
            return Double(seconds) * 1000 + Double(attoseconds) / 1e15
        }
    }

    /// `SSHTransport` with the probe timed.
    final class TimedTransport: TerminalTransport, LivenessProbing, PreparableTransport {
        let base: SSHTransport
        let timeline: Timeline

        init(base: SSHTransport, timeline: Timeline) {
            self.base = base
            self.timeline = timeline
        }

        /// Every chunk is noted with its size, to see how a repaint arrives.
        var output: AsyncStream<Data> {
            let base = self.base.output
            let timeline = self.timeline
            return AsyncStream { continuation in
                let task = Task {
                    for await chunk in base {
                        timeline.note("chunk:\(chunk.count)")
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
        var state: AsyncStream<TransportState> { base.state }
        func connect() async throws {
            timeline.note("connect")
            try await base.connect()
        }
        func prepare() async throws {
            timeline.note("prepare")
            try await base.prepare()
        }
        func write(_ data: Data) async throws { try await base.write(data) }
        func resize(cols: Int, rows: Int) async throws { try await base.resize(cols: cols, rows: rows) }
        func close() async { await base.close() }
        func probeLiveness(timeout: Duration) async -> Bool {
            timeline.note("probe-start")
            let alive = await base.probeLiveness(timeout: timeout)
            timeline.note(alive ? "probe-alive" : "probe-dead")
            return alive
        }
    }

    /// What the app has per profile: a key store with the profile's key, the known hosts.
    struct Environment: Sendable {
        let relay: TCPRelay
        let keyStore: StorageBackedKeyStore
        let keyID: SSHKeyID
        let knownHosts: FileKnownHostsStore
        let startup: String
    }

    final class Connector: Sendable {
        let environment: Environment
        let timeline: Timeline
        let engines = Mutex<[GhosttyTerminalEngine]>([])

        init(environment: Environment, timeline: Timeline) {
            self.environment = environment
            self.timeline = timeline
        }

        var factory: SessionConnectionFactory {
            SessionConnectionFactory { [self] _, size, callbacks in
                timeline.note("make")
                guard let engine = try? GhosttyTerminalEngine(cols: size.cols, rows: size.rows) else {
                    return .failure(.invalidConfiguration(detail: "engine"))
                }
                // As the app does per attempt: the key from the key store, TOFU known hosts.
                guard let signer = try? await environment.keyStore.signer(for: environment.keyID) else {
                    return .failure(.invalidConfiguration(detail: "key"))
                }
                var config = SSHConnectionConfig(
                    host: "127.0.0.1", port: Int(environment.relay.port), user: "tester",
                    authMethods: [.publicKey(SignerAuthenticator(signer))], connectTimeout: .seconds(10),
                    authenticationTimeout: .seconds(20))
                timeline.note("config")
                let startup = environment.startup
                let verifier = TrustOnFirstUseVerifier(store: environment.knownHosts) { _ in true }
                let timeline = self.timeline
                config.trace = { milestone in timeline.note("\(milestone)") }
                let transport = TimedTransport(
                    base: SSHTransport(
                        connection: config,
                        terminal: SSHTerminalConfig(
                            cols: size.cols, rows: size.rows, startupCommand: SSHStartupCommand(startup)),
                        hostKeyVerifier: verifier),
                    timeline: timeline)
                engines.withLock { $0.append(engine) }
                var callbacks = callbacks
                let onOutput = callbacks.onOutput
                callbacks.onOutput = {
                    timeline.note("first-output")
                    onOutput()
                }
                let pump = TerminalSessionPump(
                    engine: engine, transport: transport, initialSize: size, callbacks: callbacks)
                pump.wakeLatch.arm()
                return .success(SessionConnection(engine: engine, pump: pump))
            }
        }

        var lastEngine: GhosttyTerminalEngine? { engines.withLock { $0.last } }
    }

    struct Policy: Sendable {
        var name: String
        var reconnect: ReconnectPolicy
    }

    /// "after": the current behaviour. "probe first" (with `MOSHAMMER_WAKE_LEGACY=1`): the
    /// old policy (probe, then reconnect) on the current runtime. The numbers of the runtime
    /// before the change of 2026-11-11 are in ADR 0010.
    static let policies: [Policy] =
        (ProcessInfo.processInfo.environment["MOSHAMMER_WAKE_LEGACY"] == "1"
            ? [Policy(name: "probe first", reconnect: .probeThenReconnect)] : [])
        + [Policy(name: "after", reconnect: ReconnectPolicy())]

    struct Row {
        var policy: String
        var delay: Int
        var testCase: Case
        var values: [String: [Double]] = [:]
        var lost = 0
        var chips = 0
        var runs = 0
        /// Runs after which the server had more sshd sessions or Zellij clients than before.
        var leftovers = 0
    }

    static let columns: [(String, String)] = [
        ("config", "key+config"), ("probe-dead", "old dead"), ("probe-alive", "old alive"), ("tcpConnected", "TCP"),
        ("hostKeyReceived", "kex"), ("authenticated", "auth"), ("sessionReady", "pty+cmd"),
        ("first-output", "1st output"), ("swapped", "swap"), ("repainted", "repainted"), ("typed", "typed key shown"),
        ("chip", "chip shown"), ("leftover", "server leftovers"),
    ]

    @Test(.enabled(if: SSHNetem.containerExec != nil, "needs podman/docker exec for tc netem"))
    func sshWakeLatency() async throws {
        let repetitions = Int(ProcessInfo.processInfo.environment["MOSHAMMER_WAKE_RUNS"] ?? "") ?? 3
        let delays = (ProcessInfo.processInfo.environment["MOSHAMMER_WAKE_DELAYS"] ?? "0,20,60")
            .split(separator: ",").compactMap { Int($0) }
        let name = "wake-bench-\(UInt32.random(in: 0..<UInt32.max))"
        let command = try ZellijSessions.attachOrCreateCommand(name: name)
        let relay = try TCPRelay(targetPort: UInt16(SessionInteropTests.port))
        let store = StorageBackedKeyStore(storage: InMemorySecretStorage())
        let keyText = try String(
            contentsOf: SessionInteropTests.testKeys.appending(path: "tester_ed25519"), encoding: .utf8)
        let key = try await store.importOpenSSHPrivateKey(keyText, passphrase: nil, name: "tester")
        let knownHostsURL = FileManager.default.temporaryDirectory
            .appending(path: "moshammer-wake-\(UUID().uuidString)").appending(path: "known_hosts.json")
        let environment = Environment(
            relay: relay, keyStore: store, keyID: key.id, knownHosts: FileKnownHostsStore(fileURL: knownHostsURL),
            startup: command)
        var rows: [Row] = []
        defer {
            try? SSHNetem.set(nil)
            relay.stop()
            try? FileManager.default.removeItem(at: knownHostsURL.deletingLastPathComponent())
        }
        do {
            for delay in delays {
                try SSHNetem.set(delay == 0 ? nil : "delay \(delay)ms")
                for policy in Self.policies {
                    for testCase in Case.allCases {
                        var row = Row(policy: policy.name, delay: delay, testCase: testCase)
                        for run in 0..<repetitions {
                            try await Self.measure(
                                policy: policy, testCase: testCase, run: run, environment: environment,
                                into: &row)
                        }
                        rows.append(row)
                        print(Self.format([row], header: false))
                    }
                }
            }
        } catch {
            await SessionLifecycleInteropTests.removeZellijSession(name)
            throw error
        }
        try SSHNetem.set(nil)
        await SessionLifecycleInteropTests.removeZellijSession(name)
        print(Self.format(rows, header: true))
    }

    static func format(_ rows: [Row], header: Bool) -> String {
        var lines: [String] = []
        if header {
            lines.append("== ssh wake latency: ms after the wake-up, median (min–max) ==")
            lines.append(
                "| policy | one-way delay | case | " + columns.map(\.1).joined(separator: " | ") + " |")
            lines.append("|" + String(repeating: "---|", count: columns.count + 3))
        }
        for row in rows {
            let cells = columns.map { key, _ -> String in
                if key == "chip" { return "\(row.chips)/\(row.runs)" }
                if key == "leftover" { return row.testCase == .alive ? "\(row.leftovers)/\(row.runs)" : "–" }
                guard let values = row.values[key], !values.isEmpty else {
                    return key == "typed" && row.lost > 0 ? "lost \(row.lost)/\(row.runs)" : "–"
                }
                let sorted = values.sorted()
                let median = sorted[sorted.count / 2]
                var text = sorted.count == 1
                    ? String(format: "%.0f", median)
                    : String(format: "%.0f (%.0f–%.0f)", median, sorted.first!, sorted.last!)
                if key == "typed", row.lost > 0 { text += ", lost \(row.lost)" }
                return text
            }
            lines.append(
                "| \(row.policy) | \(row.delay) ms | \(row.testCase.rawValue) | " + cells.joined(separator: " | ") + " |")
        }
        return lines.joined(separator: "\n")
    }

    static func screen(_ engine: GhosttyTerminalEngine?) -> String {
        guard let engine, let state = try? engine.makeRenderState() else { return "" }
        state.update(honoringRenderHold: false)
        return state.rows().map(\.text).joined(separator: "\n")
    }

    static func measure(
        policy: Policy, testCase: Case, run: Int, environment: Environment, into row: inout Row
    ) async throws {
        let relay = environment.relay
        let timeline = Timeline()
        let clock = JumpClock()
        let connector = Connector(environment: environment, timeline: timeline)
        let chipSeen = Mutex<ContinuousClock.Instant?>(nil)
        let runtimeBox = Mutex<SessionRuntime?>(nil)
        let watching = Mutex(false)
        let runtime = SessionRuntime(
            policy: policy.reconnect, resumesRemoteSession: true, size: TerminalSize(cols: 100, rows: 30),
            factory: connector.factory,
            events: .init(onChange: {
                guard watching.withLock({ $0 }), let runtime = runtimeBox.withLock({ $0 }) else { return }
                let snapshot = runtime.snapshot
                if Self.showsChip(snapshot, now: clock.now()) {
                    chipSeen.withLock { if $0 == nil { $0 = .now } }
                }
            }),
            now: { clock.now() })
        runtimeBox.withLock { $0 = runtime }
        defer {
            runtime.close()
            runtimeBox.withLock { $0 = nil }
        }
        runtime.start()
        try await eventually(timeout: .seconds(40)) { runtime.phase == .connected || runtime.phase.isSettled }
        guard runtime.phase == .connected else { throw TimedOut() }
        try await SessionLifecycleInteropTests.waitForScreen(runtime, containing: "Zellij", timeout: .seconds(40))
        if run == 0 {
            // A fresh session: let it settle and dismiss the first-run tip.
            try await Task.sleep(for: .seconds(1))
            runtime.snapshot.live?.pump.sendInput([0x1b])
            try await Task.sleep(for: .milliseconds(500))
        }
        let marker = "mk\(UInt32.random(in: 0..<UInt32.max))"
        SessionLifecycleInteropTests.type("echo \(marker)\n", into: runtime)
        try await SessionLifecycleInteropTests.waitForScreen(runtime, containing: marker, timeout: .seconds(20))
        try await Task.sleep(for: .milliseconds(300))
        let oldEngine = runtime.snapshot.live?.engine
        let serverBefore = try SSHNetem.serverSessions()

        // Suspend.
        runtime.backgrounded()
        switch testCase {
        case .alive: break
        case .reset: relay.setMode(.resetOnClientData)
        case .silent: relay.setMode(.blackhole)
        }
        try await Task.sleep(for: .milliseconds(200))
        clock.jump(by: .seconds(60))
        watching.withLock { $0 = true }
        let typed = "w\(UInt16.random(in: 1000..<9999))"

        // Wake.
        let start = ContinuousClock.now
        runtime.foregrounded()
        var typedAt: ContinuousClock.Instant?
        var swapped = false
        let deadline = start + .seconds(25)
        while ContinuousClock.now < deadline {
            let now = ContinuousClock.now
            if typedAt == nil, now - start >= .milliseconds(100) {
                typedAt = now
                SessionLifecycleInteropTests.type(": \(typed)", into: runtime)
            }
            if Self.showsChip(runtime.snapshot, now: clock.now()) {
                chipSeen.withLock { if $0 == nil { $0 = now } }
            }
            let snapshot = runtime.snapshot
            let engine = snapshot.live?.engine
            if !swapped, engine != nil, engine !== oldEngine {
                swapped = true
                timeline.note("swapped", at: now)
            }
            let text = Self.screen(engine)
            if engine !== oldEngine || testCase == .alive, text.contains(marker) {
                timeline.note("repainted", at: now)
            }
            if text.contains(typed) {
                timeline.note("typed", at: now)
                break
            }
            if snapshot.phase == .connected, snapshot.liveIsCurrent, typedAt != nil,
                (testCase == .alive || swapped), timeline.first("repainted", after: start) != nil,
                now - start > .seconds(3)
            {
                // Usable, and the typed key never arrived.
                break
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        watching.withLock { $0 = false }
        row.runs += 1
        for (key, _) in columns where key != "chip" && key != "leftover" {
            let base = key == "typed" ? (typedAt ?? start) : start
            if let value = timeline.first(key, after: base) {
                row.values[key, default: []].append(value)
            } else if key == "typed" {
                row.lost += 1
            }
        }
        if chipSeen.withLock({ $0 }) != nil { row.chips += 1 }
        if testCase == .alive {
            // The connection prepared on speculation is gone and never started anything.
            try await Task.sleep(for: .seconds(1))
            let after = try SSHNetem.serverSessions()
            if after.sshd > serverBefore.sshd || after.clients > serverBefore.clients { row.leftovers += 1 }
        }
        if ProcessInfo.processInfo.environment["MOSHAMMER_WAKE_CHUNKS"] == "1", testCase != .alive {
            let chunks = timeline.chunks(after: start).prefix(40)
            print("chunks \(policy.name) \(testCase.rawValue): " + chunks.map { String(format: "%.0f:%d", $0.0, $0.1) }.joined(separator: " "))
        }

        // Leave the shell line empty for the next run.
        runtime.snapshot.live?.pump.sendInput([0x15])
        try await Task.sleep(for: .milliseconds(200))
        relay.setMode(.pass)
    }

    /// Whether the UI would show a state chip (or dim the screen) for this snapshot.
    static func showsChip(_ snapshot: SessionRuntime.Snapshot, now: ContinuousClock.Instant) -> Bool {
        snapshot.phase.chip(notice: snapshot.notice, wakingSince: snapshot.wakingSince, now: now) != nil
            || snapshot.phase.looksDisconnected(wakingSince: snapshot.wakingSince, now: now)
    }
}

/// `tc netem` inside the test container (root via `podman exec`/`docker exec`).
enum SSHNetem {
    static let containerExec: [String]? = {
        let environment = ProcessInfo.processInfo.environment
        if let override = environment["MOSHAMMER_CONTAINER_EXEC"] {
            let words = override.split(separator: " ").map(String.init)
            return words.isEmpty ? nil : words
        }
        let container = environment["MOSHAMMER_CONTAINER"] ?? "moshammer-testserver"
        for tool in ["podman", "docker"] {
            for directory in (environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":") {
                let path = "\(directory)/\(tool)"
                guard FileManager.default.isExecutableFile(atPath: path) else { continue }
                if (try? run([path, "exec", container, "true"]))?.status == 0 { return [path, "exec", container] }
            }
        }
        return nil
    }()

    struct Failure: Error {}

    @discardableResult
    static func run(_ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(filePath: arguments[0])
        process.arguments = Array(arguments.dropFirst())
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    @discardableResult
    static func inContainer(_ command: String) throws -> (status: Int32, output: String) {
        guard let exec = containerExec else { throw Failure() }
        return try run(exec + ["sh", "-c", command])
    }

    /// Same devices as MoshKit's interop helper: `lo` (rootless podman's port forwarder
    /// reaches sshd over it) and the default route's device (Docker).
    static func set(_ rule: String?) throws {
        let devices = "lo $(ip -o route show default | awk '{print $5; exit}')"
        if let rule {
            let result = try inContainer(
                "for d in \(devices); do tc qdisc replace dev $d root netem \(rule) || exit 1; done")
            guard result.status == 0 else { throw Failure() }
        } else {
            try inContainer("for d in \(devices); do tc qdisc del dev $d root 2>/dev/null; done; true")
        }
    }

    /// The test user's sshd processes (per signed-in connection) and Zellij clients.
    static func serverSessions() throws -> (sshd: Int, clients: Int) {
        let output = try inContainer(
            "echo $(pgrep -c -f '^sshd: tester' || true) $(pgrep -c -f '^zellij attach' || true)").output
        let numbers = output.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        guard numbers.count == 2 else { throw Failure() }
        return (numbers[0], numbers[1])
    }
}
