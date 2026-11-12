import Foundation
import NIOConcurrencyHelpers

/// Bounded hand-over of terminal output from the event loop to one async consumer.
///
/// Backpressure: the producer (the SSH channel handler) stops asking the channel for more data
/// once `highWatermark` bytes wait here. The SSH library then stops granting receive window, so
/// the server stops sending. When the consumer has taken the data, `demand` asks the channel to
/// read again. Memory is bounded by `highWatermark` plus one SSH receive window.
final class OutputBuffer: Sendable {
    private struct State {
        var pending = Data()
        var finished = false
        var paused = false
        var waiter: CheckedContinuation<Data?, Never>?
        var demand: (@Sendable () -> Void)?
    }

    private let state = NIOLockedValueBox(State())
    private let highWatermark: Int

    init(highWatermark: Int = 256 * 1024) {
        self.highWatermark = highWatermark
    }

    /// Sets the callback that resumes reading. Called by the channel handler.
    func setDemand(_ demand: @escaping @Sendable () -> Void) {
        self.state.withLockedValue { $0.demand = demand }
    }

    /// Producer side. Returns `false` when the producer should stop reading.
    func append(_ bytes: some Sequence<UInt8>) -> Bool {
        let (waiter, chunk, keepReading): (CheckedContinuation<Data?, Never>?, Data?, Bool) =
            self.state.withLockedValue { state in
                if state.finished { return (nil, nil, false) }
                state.pending.append(contentsOf: bytes)
                if let waiter = state.waiter {
                    state.waiter = nil
                    let chunk = state.pending
                    state.pending = Data()
                    return (waiter, chunk, true)
                }
                if state.pending.count >= self.highWatermark {
                    state.paused = true
                    return (nil, nil, false)
                }
                return (nil, nil, true)
            }
        waiter?.resume(returning: chunk)
        return keepReading
    }

    /// Producer side: whether reading should continue.
    var wantsMore: Bool {
        self.state.withLockedValue { !$0.paused && !$0.finished }
    }

    /// No more data will come. Buffered data is still delivered.
    func finish() {
        let waiter: CheckedContinuation<Data?, Never>? = self.state.withLockedValue { state in
            state.finished = true
            state.demand = nil
            let waiter = state.waiter
            state.waiter = nil
            return waiter
        }
        waiter?.resume(returning: nil)
    }

    /// Consumer side: everything buffered so far as one chunk, waiting if there is nothing.
    /// `nil` at the end.
    func next() async -> Data? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                let (result, demand): (Data??, (@Sendable () -> Void)?) = self.state.withLockedValue { state in
                    if !state.pending.isEmpty {
                        let chunk = state.pending
                        state.pending = Data()
                        let demand = state.paused ? state.demand : nil
                        state.paused = false
                        return (.some(chunk), demand)
                    }
                    if state.finished || Task.isCancelled || state.waiter != nil {
                        return (.some(nil), nil)
                    }
                    state.waiter = continuation
                    return (nil, nil)
                }
                if let result { continuation.resume(returning: result) }
                demand?()
            }
        } onCancel: {
            let waiter: CheckedContinuation<Data?, Never>? = self.state.withLockedValue { state in
                let waiter = state.waiter
                state.waiter = nil
                return waiter
            }
            waiter?.resume(returning: nil)
        }
    }

    /// Bytes waiting for the consumer (for tests).
    var bufferedByteCount: Int {
        self.state.withLockedValue { $0.pending.count }
    }
}
