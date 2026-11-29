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

    /// Each chunk is fetched when the consumer asks for it, so the back-pressure of
    /// `SSHExecStream` reaches the host: a command that prints faster than the consumer
    /// reads blocks in its write. (A task that copied the chunks into a stream of its own
    /// would take them as fast as they come and keep them without limit.)
    public nonisolated func stream(_ command: String) -> AsyncThrowingStream<Data, any Error> {
        let pull = Pull(host: self, command: command)
        return AsyncThrowingStream(unfolding: { try await pull.next() })
    }

    /// One streamed command: the channel is opened by the first `next()`. For one consumer.
    /// Cancelling the consumer's task, or dropping the stream, closes the channel
    /// (`SSHExecStream`).
    private actor Pull {
        private let host: SSHWalkingHost
        private let command: String
        private var open: (connection: SSHConnection, stream: SSHExecStream)?
        private var over = false

        init(host: SSHWalkingHost, command: String) {
            self.host = host
            self.command = command
        }

        func next() async throws -> Data? {
            if self.over { return nil }
            do {
                let open = try await self.opened()
                var chunks = open.stream.makeAsyncIterator()
                if let chunk = try await chunks.next() { return chunk }
                self.over = true
                self.open = nil
                return nil
            } catch {
                self.over = true
                if let open = self.open {
                    self.open = nil
                    await self.host.drop(open.connection, after: error)
                }
                throw error
            }
        }

        private func opened() async throws -> (connection: SSHConnection, stream: SSHExecStream) {
            if let open = self.open { return open }
            let connection = try await self.host.current()
            let open = (connection, connection.execStream(self.command))
            self.open = open
            return open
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

    fileprivate func current() async throws -> SSHConnection {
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
    fileprivate func drop(_ connection: SSHConnection, after error: any Error) async {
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
