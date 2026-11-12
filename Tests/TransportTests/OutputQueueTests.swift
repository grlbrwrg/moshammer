import Foundation
import Testing

@testable import Transport

@Suite(.timeLimit(.minutes(1)))
struct OutputQueueTests {
    @Test func deliversInOrderAndCoalesces() async {
        let queue = OutputQueue(highWatermark: 100)
        #expect(queue.push(Data([1, 2])))
        #expect(queue.push(Data([3])))
        #expect(queue.bufferedByteCount == 3)
        #expect(await queue.next() == Data([1, 2, 3]))
        #expect(queue.bufferedByteCount == 0)
        queue.finish()
        #expect(await queue.next() == nil)
    }

    @Test func pushReportsCongestionAtTheWatermark() async {
        let queue = OutputQueue(highWatermark: 10)
        #expect(queue.push(Data(count: 9)))
        #expect(!queue.isCongested)
        #expect(!queue.push(Data(count: 1)))
        #expect(queue.isCongested)
        #expect(await queue.next()?.count == 10)
        #expect(!queue.isCongested)
    }

    @Test func sendWaitsWhileCongestedAndGoesOnAfterTheConsumerTookTheBacklog() async {
        let queue = OutputQueue(highWatermark: 4)
        let sent = Counter()
        let producer = Task {
            for byte in UInt8(0)..<8 {
                await queue.send(Data(repeating: byte, count: 4))
                sent.increment()
            }
        }
        // The first chunk fills the queue: the producer waits inside its first `send`.
        try? await Task.sleep(for: .milliseconds(150))
        #expect(sent.value == 0)
        #expect(queue.bufferedByteCount == 4)

        var received = Data()
        while received.count < 32, let chunk = await queue.next() {
            // Never more than the watermark plus the chunk that crossed it.
            #expect(chunk.count <= 8)
            received.append(chunk)
        }
        await producer.value
        #expect(sent.value == 8)
        #expect(received == Data((UInt8(0)..<8).flatMap { [UInt8](repeating: $0, count: 4) }))
    }

    @Test func aWaitingConsumerGetsThePushedChunk() async {
        let queue = OutputQueue()
        async let first = queue.next()
        try? await Task.sleep(for: .milliseconds(50))
        queue.push(Data([42]))
        #expect(await first == Data([42]))
    }

    @Test func finishDeliversWhatIsQueuedAndReleasesProducersAndConsumer() async {
        let queue = OutputQueue(highWatermark: 1)
        let blocked = Task { await queue.send(Data([1, 2])) }
        try? await Task.sleep(for: .milliseconds(50))
        queue.finish()
        await blocked.value
        // After the end nothing is queued any more.
        #expect(queue.push(Data([9])))
        #expect(await queue.next() == Data([1, 2]))
        #expect(await queue.next() == nil)

        let empty = OutputQueue()
        async let waiting = empty.next()
        try? await Task.sleep(for: .milliseconds(50))
        empty.finish()
        #expect(await waiting == nil)
    }

    @Test func cancelledProducerAndConsumerReturn() async {
        let queue = OutputQueue(highWatermark: 1)
        let producer = Task { await queue.send(Data([1])) }
        try? await Task.sleep(for: .milliseconds(50))
        producer.cancel()
        await producer.value
        #expect(queue.bufferedByteCount == 1)

        let idle = OutputQueue()
        let consumer = Task { await idle.next() }
        try? await Task.sleep(for: .milliseconds(50))
        consumer.cancel()
        #expect(await consumer.value == nil)
    }

    @Test func theStreamEndsAfterFinish() async {
        let queue = OutputQueue()
        queue.push(Data("ab".utf8))
        queue.push(Data("c".utf8))
        queue.finish()
        var all = Data()
        for await chunk in queue.stream { all.append(chunk) }
        #expect(all == Data("abc".utf8))
    }
}
