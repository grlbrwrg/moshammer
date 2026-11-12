import Synchronization
import Testing

@testable import Transport

struct ConnectTraceTests {
    @Test func marksAreListedInMillisecondsSinceTheFirst() {
        let clock = Mutex(ContinuousClock.now)
        let trace = ConnectTrace(now: { clock.withLock { $0 } })
        trace.mark("launch")
        clock.withLock { $0 += .milliseconds(12) }
        trace.mark("start")
        clock.withLock { $0 += .milliseconds(1500) }
        trace.mark("heard")
        #expect(trace.report == "0 launch\n12 start\n1512 heard")
    }

    @Test func aRepeatedNameIsCutOffAndCounted() {
        let trace = ConnectTrace()
        for _ in 0..<20 { trace.mark("tx") }
        trace.mark("heard")
        let lines = trace.report.split(separator: "\n")
        #expect(lines.filter { $0.hasSuffix(" tx") }.count == ConnectTrace.limitPerName)
        #expect(lines.contains { $0.hasSuffix(" heard") })
        #expect(lines.last == "(tx ×20)")
    }
}
