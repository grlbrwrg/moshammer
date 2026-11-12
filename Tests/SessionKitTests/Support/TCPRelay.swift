import Foundation

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// A TCP relay on 127.0.0.1 in front of the test server, standing in for the path a phone's
/// connection takes (NAT, carrier network). Each accepted connection ("flow") is copied to
/// the target and back by a thread of its own. `setMode` changes the flows that exist at
/// that moment (the connection that was open while the app was suspended); later flows
/// always pass. Test-only; plain sockets so that it needs nothing beyond the test target.
final class TCPRelay: @unchecked Sendable {
    enum Mode: Sendable {
        /// Bytes pass both ways.
        case pass
        /// Bytes are read and dropped both ways, nothing is answered: what the phone sees
        /// after a NAT forgot the flow and drops its packets (the kernel here still
        /// acknowledges at the TCP level, which the SSH client cannot tell from loss).
        case blackhole
        /// The next bytes from the client are answered with a reset (and the server side is
        /// closed): a NAT or server that no longer knows the connection and says so.
        case resetOnClientData
    }

    private final class Flow: @unchecked Sendable {
        let client: Int32
        let server: Int32
        let lock = NSLock()
        var mode = Mode.pass
        var closed = false

        init(client: Int32, server: Int32) {
            self.client = client
            self.server = server
        }

        var currentMode: Mode { lock.withLock { mode } }

        func shut(reset: Bool) {
            lock.withLock {
                guard !closed else { return }
                closed = true
                if reset {
                    var linger = linger(l_onoff: 1, l_linger: 0)
                    _ = setsockopt(client, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout<linger>.size))
                }
                _ = Glibc.close(client)
                _ = Glibc.close(server)
            }
        }
    }

    let port: UInt16
    private let listener: Int32
    private let targetPort: UInt16
    private let lock = NSLock()
    private var flows: [Flow] = []
    private var stopped = false

    init(targetPort: UInt16) throws {
        self.targetPort = targetPort
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        guard fd >= 0 else { throw RelayError("socket") }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = Self.loopback(port: 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else { throw RelayError("bind/listen") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        listener = fd
        port = UInt16(bigEndian: address.sin_port)
        let thread = Thread { [self] in acceptLoop() }
        thread.start()
    }

    struct RelayError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static func loopback(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    /// Changes every flow that is open now.
    func setMode(_ mode: Mode) {
        let current = lock.withLock { flows }
        for flow in current { flow.lock.withLock { flow.mode = mode } }
    }

    var flowCount: Int { lock.withLock { flows.count } }

    func stop() {
        let current = lock.withLock { () -> [Flow] in
            stopped = true
            return flows
        }
        _ = Glibc.shutdown(listener, Int32(SHUT_RDWR))
        _ = Glibc.close(listener)
        for flow in current { flow.shut(reset: false) }
    }

    private func acceptLoop() {
        while true {
            let client = accept(listener, nil, nil)
            if client < 0 {
                if lock.withLock({ stopped }) { return }
                if errno == EINTR { continue }
                return
            }
            var one: Int32 = 1
            _ = setsockopt(client, Int32(IPPROTO_TCP), TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            let server = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            var address = Self.loopback(port: targetPort)
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Glibc.connect(server, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else {
                _ = Glibc.close(client)
                _ = Glibc.close(server)
                continue
            }
            _ = setsockopt(server, Int32(IPPROTO_TCP), TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            let flow = Flow(client: client, server: server)
            lock.withLock { flows.append(flow) }
            let thread = Thread { Self.run(flow) }
            thread.start()
        }
    }

    private static func run(_ flow: Flow) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var fds = [
            pollfd(fd: flow.client, events: Int16(POLLIN), revents: 0),
            pollfd(fd: flow.server, events: Int16(POLLIN), revents: 0),
        ]
        while !flow.lock.withLock({ flow.closed }) {
            fds[0].revents = 0
            fds[1].revents = 0
            let ready = poll(&fds, 2, 100)
            if ready <= 0 { continue }
            for (index, from, to) in [(0, flow.client, flow.server), (1, flow.server, flow.client)] {
                guard fds[index].revents != 0 else { continue }
                let count = read(from, &buffer, buffer.count)
                if count <= 0 {
                    flow.shut(reset: false)
                    return
                }
                switch flow.currentMode {
                case .pass:
                    var offset = 0
                    while offset < count {
                        let written = buffer.withUnsafeBytes { write(to, $0.baseAddress! + offset, count - offset) }
                        if written <= 0 {
                            flow.shut(reset: false)
                            return
                        }
                        offset += written
                    }
                case .blackhole:
                    break
                case .resetOnClientData:
                    if index == 0 {
                        flow.shut(reset: true)
                        return
                    }
                }
            }
        }
    }
}
