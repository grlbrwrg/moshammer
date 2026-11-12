import Foundation
import NIOCore

/// Limits for a one-shot command.
public struct SSHExecOptions: Sendable {
    /// Cap for stdout and for stderr, each. Bytes beyond it are dropped and
    /// ``SSHExecResult/truncated`` is set.
    public var maxOutputBytes: Int
    /// Limit for the whole command, including opening the channel.
    public var timeout: Duration
    /// Sent as `env` requests (see ``SSHTerminalConfig/environment``).
    public var environment: [SSHEnvironmentVariable]

    public init(
        maxOutputBytes: Int = 1024 * 1024,
        timeout: Duration = .seconds(15),
        environment: [SSHEnvironmentVariable] = []
    ) {
        self.maxOutputBytes = maxOutputBytes
        self.timeout = timeout
        self.environment = environment
    }
}

/// The outcome of a one-shot command.
///
/// The output may hold secrets (`mosh-server` prints its session key), so the description
/// shows sizes only. Do not log `stdout` or `stderr`.
public struct SSHExecResult: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public var stdout: Data
    public var stderr: Data
    /// `nil` when the server reported none (the command was killed by a signal, or the
    /// channel closed early).
    public var exitStatus: Int?
    /// The signal name without `SIG` when the command was killed by a signal.
    public var exitSignal: String?
    /// `true` when output was dropped because of ``SSHExecOptions/maxOutputBytes``.
    public var truncated: Bool

    public init(stdout: Data, stderr: Data, exitStatus: Int?, exitSignal: String?, truncated: Bool) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitStatus = exitStatus
        self.exitSignal = exitSignal
        self.truncated = truncated
    }

    /// stdout decoded as UTF-8 (invalid sequences are replaced).
    public var stdoutText: String { String(decoding: self.stdout, as: UTF8.self) }
    /// stderr decoded as UTF-8 (invalid sequences are replaced).
    public var stderrText: String { String(decoding: self.stderr, as: UTF8.self) }

    public var description: String {
        let status = self.exitStatus.map(String.init) ?? "none"
        return "SSHExecResult(exitStatus: \(status), stdout: \(self.stdout.count) bytes, "
            + "stderr: \(self.stderr.count) bytes, truncated: \(self.truncated))"
    }

    public var debugDescription: String { self.description }
}

extension SSHConnection {
    /// Runs `command` on a fresh exec channel (no PTY) of this connection and collects its output.
    ///
    /// Throws ``TransportError``: `.timeout(.command)` when the limit is hit,
    /// `.channelRequestRefused`, `.channelOpenFailed` or `.channelClosed`.
    ///
    /// A timeout closes the channel. Without a PTY, sshd then only closes the command's
    /// pipes: the remote command keeps running until it ends by itself or writes to the
    /// closed pipe.
    ///
    /// - Parameter stdin: bytes for the command's standard input, followed by EOF (for
    ///   `cat > file`). `nil`: nothing is sent and the input stays open, as before.
    public func exec(
        _ command: String, stdin: Data? = nil, options: SSHExecOptions = SSHExecOptions()
    ) async throws -> SSHExecResult {
        let request = SessionRequest(environment: options.environment, pty: nil, command: command, stdin: stdin)
        let session = self.openSession(
            request: request,
            sink: .collect(limit: max(0, options.maxOutputBytes)),
            timeout: TimeAmount(options.timeout),
            timeoutCovers: .wholeSession,
            timeoutError: .timeout(.command)
        )
        // `ready` fails together with `ended`; only `ended` is awaited.
        session.ready.whenFailure { _ in }
        let end: SessionEnd
        do {
            end = try await session.ended.get()
        } catch {
            throw ErrorMapping.sessionError(error)
        }
        return SSHExecResult(
            stdout: end.stdout,
            stderr: end.stderr,
            exitStatus: end.exitStatus,
            exitSignal: end.exitSignal,
            truncated: end.truncated
        )
    }
}

/// One-shot commands over SSH, for `zellij list-sessions -n`, the Mosh bootstrap and the
/// config file sync (ADR 0017).
public enum SSHExec {
    /// Connects, runs `command` and disconnects.
    public static func run(
        _ command: String,
        stdin: Data? = nil,
        config: SSHConnectionConfig,
        hostKeyVerifier: any HostKeyVerifier,
        options: SSHExecOptions = SSHExecOptions()
    ) async throws -> SSHExecResult {
        var config = config
        config.keepaliveInterval = nil
        let connection = try await SSHConnection.connect(config, hostKeyVerifier: hostKeyVerifier)
        do {
            let result = try await connection.exec(command, stdin: stdin, options: options)
            await connection.close()
            return result
        } catch {
            await connection.close()
            throw error
        }
    }

    /// Runs `command` on an existing connection.
    public static func run(
        _ command: String,
        stdin: Data? = nil,
        on connection: SSHConnection,
        options: SSHExecOptions = SSHExecOptions()
    ) async throws -> SSHExecResult {
        try await connection.exec(command, stdin: stdin, options: options)
    }
}
