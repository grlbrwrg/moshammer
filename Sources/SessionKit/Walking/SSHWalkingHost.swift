import Foundation
import Transport

/// The side channel over one SSH connection, opened when first needed and again after it
/// was lost. Keepalive stays on: during an hour of following panes it is what notices a
/// dead connection.
public actor SSHWalkingHost: WalkingHost {
    public typealias Connect = @Sendable () async throws -> SSHConnection

    private let connect: Connect
    private let commandTimeout: Duration
    private var connection: SSHConnection?
    private var connecting: Task<SSHConnection, any Error>?
    private var closed = false

    /// - Parameter connect: opens an authenticated connection (the profile's key or
    ///   password, the known-hosts check).
    public init(commandTimeout: Duration = .seconds(15), connect: @escaping Connect) {
        self.connect = connect
        self.commandTimeout = commandTimeout
    }

    public func run(_ command: String) async throws -> SSHExecResult {
        let connection = try await self.current()
        do {
            return try await connection.exec(
                command, options: SSHExecOptions(maxOutputBytes: 1024 * 1024, timeout: self.commandTimeout))
        } catch {
            await self.drop(connection, after: error)
            throw error
        }
    }

    public nonisolated func stream(_ command: String) -> AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let connection = try await self.current()
                    let stream = connection.execStream(command)
                    do {
                        for try await chunk in stream { continuation.yield(chunk) }
                        continuation.finish()
                    } catch {
                        await self.drop(connection, after: error)
                        continuation.finish(throwing: error)
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Closes the connection; later calls fail.
    public func close() async {
        self.closed = true
        self.connecting?.cancel()
        self.connecting = nil
        if let connection = self.connection {
            self.connection = nil
            await connection.close()
        }
    }

    private func current() async throws -> SSHConnection {
        if self.closed { throw TransportError.notConnected }
        if let connection = self.connection { return connection }
        if let connecting = self.connecting { return try await connecting.value }
        let task = Task { try await self.connect() }
        self.connecting = task
        do {
            let connection = try await task.value
            self.connecting = nil
            if self.closed {
                await connection.close()
                throw TransportError.notConnected
            }
            self.connection = connection
            return connection
        } catch {
            self.connecting = nil
            throw error
        }
    }

    /// After a failure that is the connection's, not the command's, the next call connects
    /// anew.
    private func drop(_ connection: SSHConnection, after error: any Error) async {
        guard let error = error as? TransportError else { return }
        switch error {
        case .timeout(.command), .channelRequestRefused:
            return
        default:
            break
        }
        if self.connection === connection { self.connection = nil }
        await connection.close()
    }
}
