// MOSHAMMER PATCH (see ../../MOSHAMMER_PATCH.md): keepalive. Not part of upstream swift-nio-ssh.
// Licensed under Apache License v2.0, like the rest of this module.

import NIOCore

extension NIOSSHHandler {
    /// Sends an OpenSSH-style `keepalive@openssh.com` global request with `want-reply`.
    ///
    /// This function is **not** thread-safe: it may only be called from on the channel.
    ///
    /// `promise` succeeds when the peer answers at all: RFC 4254 §4 requires
    /// `SSH_MSG_REQUEST_FAILURE` for unknown requests, which is the normal answer and proves the
    /// peer is alive. It fails if the request cannot be sent or the connection goes away.
    public func sendKeepAliveRequest(promise: EventLoopPromise<Void>?) {
        guard let channel = self.channel else {
            promise?.fail(ChannelError.ioOnClosedChannel)
            return
        }
        let reply = channel.eventLoop.makePromise(of: ByteBuffer?.self)
        reply.futureResult.whenComplete { result in
            switch result {
            case .success:
                promise?.succeed(())
            case .failure(let error as NIOSSHError) where error.type == .globalRequestRefused:
                promise?.succeed(())
            case .failure(let error):
                promise?.fail(error)
            }
        }
        let message = SSHMessage.GlobalRequestMessage(
            wantReply: true,
            type: .unknown("keepalive@openssh.com", channel.allocator.buffer(capacity: 0))
        )
        self.sendGlobalRequestMessage(message, promise: reply)
    }
}
