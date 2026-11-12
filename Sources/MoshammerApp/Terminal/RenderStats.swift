#if canImport(UIKit)
import QuartzCore
import SessionKit

/// Numbers for the debug HUD, collected per display-link tick and reported
/// once a second.
@MainActor
final class RenderStats {
    struct Report {
        /// Frames actually redrawn per second.
        var fps = 0.0
        var averageFrameMs = 0.0
        var maxFrameMs = 0.0
        var dirtyRowsPerFrame = 0.0
        var rasterizedRowsPerFrame = 0.0
        var bytesReceivedPerSecond = 0.0
        var bytesSentPerSecond = 0.0
        /// Display-link callbacks per second (drawn or not).
        var ticksPerSecond = 0.0
        /// Display refreshes that passed without a callback: the main thread
        /// was busy with drawing or with Core Animation's commit.
        var lateTicks = 0
        /// Display ticks skipped in this interval because of a render hold.
        var heldTicks = 0
        /// Render holds (synchronized-output frames) since the session started.
        var totalHolds = 0
    }

    private var frames = 0
    private var totalMs = 0.0
    private var maxMs = 0.0
    private var dirtyRows = 0
    private var rasterizedRows = 0
    private var heldTicks = 0
    private var totalHolds = 0
    private var ticks = 0
    private var lateTicks = 0
    private var lastCounters = ThroughputCounters.Snapshot()
    private var lastReport = CACurrentMediaTime()

    func recordFrame(milliseconds: Double, result: RenderFrameResult) {
        frames += 1
        totalMs += milliseconds
        maxMs = max(maxMs, milliseconds)
        dirtyRows += result.dirtyRows
        rasterizedRows += result.rasterizedRows
    }

    func recordTick() {
        ticks += 1
    }

    func recordLateTicks(_ count: Int) {
        lateTicks += count
    }

    func recordHeldTick(startsHold: Bool) {
        heldTicks += 1
        if startsHold { totalHolds += 1 }
    }

    func reset() {
        totalHolds = 0
        lastCounters = ThroughputCounters.Snapshot()
        _ = report(counters: nil)
    }

    /// The numbers since the previous call; starts a new interval.
    func report(counters: ThroughputCounters.Snapshot?) -> Report {
        let now = CACurrentMediaTime()
        let seconds = max(0.001, now - lastReport)
        var report = Report()
        report.fps = Double(frames) / seconds
        if frames > 0 {
            report.averageFrameMs = totalMs / Double(frames)
            report.dirtyRowsPerFrame = Double(dirtyRows) / Double(frames)
            report.rasterizedRowsPerFrame = Double(rasterizedRows) / Double(frames)
        }
        report.maxFrameMs = maxMs
        report.ticksPerSecond = Double(ticks) / seconds
        report.lateTicks = lateTicks
        report.heldTicks = heldTicks
        report.totalHolds = totalHolds
        if let counters {
            // A new session starts its counters at zero again.
            if counters.bytesReceived >= lastCounters.bytesReceived, counters.bytesSent >= lastCounters.bytesSent {
                report.bytesReceivedPerSecond = Double(counters.bytesReceived - lastCounters.bytesReceived) / seconds
                report.bytesSentPerSecond = Double(counters.bytesSent - lastCounters.bytesSent) / seconds
            }
            lastCounters = counters
        }

        frames = 0
        totalMs = 0
        maxMs = 0
        dirtyRows = 0
        rasterizedRows = 0
        heldTicks = 0
        ticks = 0
        lateTicks = 0
        lastReport = now
        return report
    }

    static func formatRate(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond >= 1_000_000 { return String(format: "%.2f MB/s", bytesPerSecond / 1_000_000) }
        if bytesPerSecond >= 1000 { return String(format: "%.1f kB/s", bytesPerSecond / 1000) }
        return String(format: "%.0f B/s", bytesPerSecond)
    }
}
#endif
