import Foundation
import Synchronization
import Transport

/// The config file on the host. `SSHConfigSyncRemote` in the app; tests use a fake.
public protocol ConfigSyncRemote: Sendable {
    func read() async throws(ConfigSyncFailure) -> ConfigSyncRemoteFile
    /// Replaces the file atomically (creating its folder).
    func write(_ data: Data) async throws(ConfigSyncFailure)
}

/// Set by a password provider that had nothing to offer, so that the failed sign-in can
/// be reported as "needs sign-in" instead of a prompt.
public final class ConfigSyncPasswordFlag: Sendable {
    private let missing = Mutex(false)

    public init() {}

    public func setMissing() { missing.withLock { $0 = true } }
    public var isMissing: Bool { missing.withLock { $0 } }
}

/// The remote file over SSH exec channels: one short connection per operation, with the
/// profile's sign-in and the app's host key rules. The verifier must not ask anything (an
/// unknown host is refused), and the password provider must not prompt. File content is
/// never logged or put into an error.
public struct SSHConfigSyncRemote: ConfigSyncRemote {
    public var config: SSHConnectionConfig
    public var hostKeyVerifier: any HostKeyVerifier
    public var path: String
    public var timeout: Duration
    /// See `ConfigSyncPasswordFlag`.
    public var passwordFlag: ConfigSyncPasswordFlag?

    public init(
        config: SSHConnectionConfig, hostKeyVerifier: any HostKeyVerifier, path: String,
        timeout: Duration = .seconds(15), passwordFlag: ConfigSyncPasswordFlag? = nil
    ) {
        self.config = config
        self.hostKeyVerifier = hostKeyVerifier
        self.path = path
        self.timeout = timeout
        self.passwordFlag = passwordFlag
    }

    public func read() async throws(ConfigSyncFailure) -> ConfigSyncRemoteFile {
        let command: String
        do { command = try ConfigSyncCommands.read(path: path) } catch { throw .invalidPath(error) }
        let limit = ConfigSyncCommands.maxBytes
        let result = try await run(command, stdin: nil, maxOutputBytes: limit + 1)
        switch result.exitStatus {
        case 0:
            if result.truncated || result.stdout.count > limit { return .tooLarge }
            return .content(result.stdout)
        case ConfigSyncCommands.missingStatus: return .missing
        case ConfigSyncCommands.notAFileStatus: throw .notAFile
        default: throw .unreachable(Self.statusMessage("reading the file", result))
        }
    }

    public func write(_ data: Data) async throws(ConfigSyncFailure) {
        let command: String
        do { command = try ConfigSyncCommands.write(path: path) } catch { throw .invalidPath(error) }
        let result = try await run(command, stdin: data, maxOutputBytes: 4096)
        switch result.exitStatus {
        case 0: return
        case ConfigSyncCommands.notAFileStatus: throw .notAFile
        default: throw .writeFailed(Self.statusMessage("writing the file", result))
        }
    }

    /// Exit status only: stderr could quote the path's content or the environment.
    private static func statusMessage(_ what: String, _ result: SSHExecResult) -> String {
        result.exitStatus.map { "\(what) failed on the host (exit status \($0))" } ?? "\(what) failed on the host"
    }

    private func run(_ command: String, stdin: Data?, maxOutputBytes: Int) async throws(ConfigSyncFailure) -> SSHExecResult {
        do {
            return try await SSHExec.run(
                command, stdin: stdin, config: config, hostKeyVerifier: hostKeyVerifier,
                options: SSHExecOptions(maxOutputBytes: maxOutputBytes, timeout: timeout))
        } catch let error as TransportError {
            switch error {
            case .authenticationFailed where passwordFlag?.isMissing == true: throw .needsSignIn
            case .hostKeyUnknown, .hostKeyRejected: throw .hostKeyUnconfirmed
            case .hostKeyMismatch: throw .hostKeyChanged
            default: throw .unreachable(error.userMessage)
            }
        } catch {
            throw .unreachable("the connection failed")
        }
    }
}
