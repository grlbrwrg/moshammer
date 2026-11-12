import Foundation
import NIOCore
import NIOPosix

#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif

/// What a UDP socket reports besides datagrams.
enum UDPLinkEvent: Sendable {
    case datagram([UInt8])
    /// ICMP port unreachable for an earlier datagram (`ECONNREFUSED`).
    case refused
    /// Any other socket error (network down, no route, …): the local address is probably gone.
    case failed
    /// The socket was closed.
    case closed
}

/// One connected UDP socket to the server, on an ephemeral local port. A session replaces it
/// whenever the local address may have changed (roaming), so nothing depends on the local
/// address. Uses BSD sockets through swift-nio on every platform.
final class UDPLink: Sendable {
    private let channel: any Channel
    private let remote: SocketAddress

    private init(channel: any Channel, remote: SocketAddress) {
        self.channel = channel
        self.remote = remote
    }

    /// `host` must be an IP literal.
    static func open(
        host: String,
        port: Int,
        onEvent: @escaping @Sendable (UDPLinkEvent) -> Void
    ) async throws -> UDPLink {
        let remote = try SocketAddress(ipAddress: host, port: port)
        let channel = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelOption(ChannelOptions.socketOption(.so_rcvbuf), value: 1 << 20)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(Handler(onEvent: onEvent))
                }
            }
            .connect(to: remote)
            .get()
        return UDPLink(channel: channel, remote: remote)
    }

    func send(_ datagram: [UInt8], onFailure: @escaping @Sendable () -> Void) {
        var buffer = self.channel.allocator.buffer(capacity: datagram.count)
        buffer.writeBytes(datagram)
        let envelope = AddressedEnvelope(remoteAddress: self.remote, data: buffer)
        self.channel.writeAndFlush(envelope).whenFailure { _ in onFailure() }
    }

    func close() {
        self.channel.close(promise: nil)
    }

    private final class Handler: ChannelInboundHandler {
        typealias InboundIn = AddressedEnvelope<ByteBuffer>

        private let onEvent: @Sendable (UDPLinkEvent) -> Void

        init(onEvent: @escaping @Sendable (UDPLinkEvent) -> Void) {
            self.onEvent = onEvent
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var buffer = self.unwrapInboundIn(data).data
            self.onEvent(.datagram(buffer.readBytes(length: buffer.readableBytes) ?? []))
        }

        func errorCaught(context: ChannelHandlerContext, error: any Error) {
            if let error = error as? IOError, error.errnoCode == ECONNREFUSED {
                self.onEvent(.refused)
            } else {
                self.onEvent(.failed)
            }
        }

        func channelInactive(context: ChannelHandlerContext) {
            self.onEvent(.closed)
        }
    }
}

/// Name resolution for the UDP target.
enum AddressResolver {
    /// `true` for an IPv4 or IPv6 literal.
    static func isIPLiteral(_ host: String) -> Bool {
        (try? SocketAddress(ipAddress: host, port: 0)) != nil
    }

    /// All addresses of `host` as IP literals, in resolver order, without duplicates.
    /// Blocks in `getaddrinfo`; call it off the cooperative pool's critical paths.
    static func resolve(_ host: String) -> [String] {
        if self.isIPLiteral(host) { return [host] }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        #if canImport(Glibc)
        hints.ai_socktype = Int32(SOCK_DGRAM.rawValue)
        #else
        hints.ai_socktype = SOCK_DGRAM
        #endif
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return [] }
        defer { freeaddrinfo(first) }
        var result: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let entry = cursor {
            if let address = entry.pointee.ai_addr {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let status = getnameinfo(
                    address, entry.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST)
                if status == 0 {
                    let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                    // Scoped link-local addresses ("fe80::1%eth0") are not usable as literals here.
                    let literal = String(decoding: bytes, as: UTF8.self)
                    if self.isIPLiteral(literal), !result.contains(literal) { result.append(literal) }
                }
            }
            cursor = entry.pointee.ai_next
        }
        return result
    }
}
