import Foundation
import NIOConcurrencyHelpers

/// A bounded hand-over of terminal output from producers to the one consumer of a
/// transport's `output` stream, for transports that are not fed by an SSH channel
/// (Mosh, and the wrapper that forwards a leg's output).
///
/// An `AsyncStream` made with `makeStream` buffers without limit: when the consumer (the
/// terminal engine) falls behind, everything the network delivers piles up in memory. This
/// queue counts the bytes that wait and gives the producer two ways to hold back:
/// - `send` suspends while `highWatermark` bytes or more are waiting (a forwarding task
///   then stops reading its source, which pushes the pressure further up);
/// - `push` never waits and `isCongested` tells the producer to stop producing (Mosh stops
///   taking datagrams, which the protocol treats as packet loss and repairs).
///
/// Memory is bounded by `highWatermark` plus one chunk per producer. Chunks keep their
/// order per producer; the consumer gets everything that waits as one chunk. Nothing is
/// logged and nothing is dropped.
public final class OutputQueue: Sendable {
    private struct State {
        var pending = Data()
        var finished = false
        var consumer: CheckedContinuation<Data?, Never>?
        var producers: [UInt64: CheckedContinuation<Void, Never>] = [:]
        var nextProducer: UInt64 = 0
    }

    private let state = NIOLockedValueBox(State())
    public let highWatermark: Int

    public init(highWatermark: Int = 1 << 20) {
        self.highWatermark = max(1, highWatermark)
    }

    /// The consumer's side, for a transport's `output`. Single consumer. Ends after
    /// `finish()`, once everything that was queued before it has been delivered.
    public var stream: AsyncStream<Data> {
        AsyncStream(unfolding: { await self.next() })
    }

    /// Bytes waiting for the consumer.
    public var bufferedByteCount: Int {
        self.state.withLockedValue { $0.pending.count }
    }

    /// `highWatermark` bytes or more are waiting: the producer should hold back.
    public var isCongested: Bool {
        self.state.withLockedValue { !$0.finished && $0.pending.count >= self.highWatermark }
    }

    /// Queues a chunk without waiting. After `finish()` the chunk is discarded.
    /// Returns `false` when the queue is congested afterwards.
    @discardableResult
    public func push(_ chunk: Data) -> Bool {
        let (consumer, delivery, room): (CheckedContinuation<Data?, Never>?, Data?, Bool) =
            self.state.withLockedValue { state in
                if state.finished { return (nil, nil, true) }
                state.pending.append(chunk)
                if let consumer = state.consumer, !state.pending.isEmpty {
                    state.consumer = nil
                    let delivery = state.pending
                    state.pending = Data()
                    return (consumer, delivery, true)
                }
                return (nil, nil, state.pending.count < self.highWatermark)
            }
        consumer?.resume(returning: delivery)
        return room
    }

    /// Queues a chunk, then waits while the queue is congested: until the consumer took
    /// what waits, the queue is finished, or the calling task is cancelled.
    public func send(_ chunk: Data) async {
        guard !self.push(chunk) else { return }
        let id = self.state.withLockedValue { state -> UInt64 in
            state.nextProducer &+= 1
            return state.nextProducer
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let wait = self.state.withLockedValue { state -> Bool in
                    // Checked again under the lock: the consumer may have caught up meanwhile.
                    guard !state.finished, state.pending.count >= self.highWatermark, !Task.isCancelled else {
                        return false
                    }
                    state.producers[id] = continuation
                    return true
                }
                if !wait { continuation.resume() }
            }
        } onCancel: {
            self.state.withLockedValue { $0.producers.removeValue(forKey: id) }?.resume()
        }
    }

    /// No more output will come. What is queued is still delivered; waiting producers go on.
    public func finish() {
        let (consumer, producers): (CheckedContinuation<Data?, Never>?, [CheckedContinuation<Void, Never>]) =
            self.state.withLockedValue { state in
                state.finished = true
                let producers = Array(state.producers.values)
                state.producers = [:]
                // A waiting consumer means nothing is queued.
                let consumer = state.consumer
                state.consumer = nil
                return (consumer, producers)
            }
        consumer?.resume(returning: nil)
        for producer in producers { producer.resume() }
    }

    /// Everything queued so far as one chunk, waiting if there is nothing. `nil` at the end.
    func next() async -> Data? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                let (result, producers): (Data??, [CheckedContinuation<Void, Never>]) =
                    self.state.withLockedValue { state in
                        if !state.pending.isEmpty {
                            let chunk = state.pending
                            state.pending = Data()
                            let producers = Array(state.producers.values)
                            state.producers = [:]
                            return (.some(chunk), producers)
                        }
                        if state.finished || Task.isCancelled || state.consumer != nil {
                            return (.some(nil), [])
                        }
                        state.consumer = continuation
                        return (nil, [])
                    }
                if let result { continuation.resume(returning: result) }
                for producer in producers { producer.resume() }
            }
        } onCancel: {
            let consumer: CheckedContinuation<Data?, Never>? = self.state.withLockedValue { state in
                let consumer = state.consumer
                state.consumer = nil
                return consumer
            }
            consumer?.resume(returning: nil)
        }
    }
}
