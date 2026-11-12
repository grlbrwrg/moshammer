/// Limits how often remote output is drawn (`app.output_fps`).
///
/// Text that scrolls past cannot be read at 60 or 120 frames a second, and every frame
/// costs rasterizing the rows that changed. The limit only spaces frames that follow each
/// other: the first frame after a quiet moment is drawn at once, so a typed character's
/// echo is not delayed. Anything the user does on the device (typing, scrolling, selecting,
/// resizing) lifts the limit for a moment, so local scrolling stays at the display's rate.
///
/// Times are seconds on any monotonic clock (the display link's timestamps).
public struct OutputFrameLimiter: Sendable, Equatable {
    public static let defaultFramesPerSecond = 30
    public static let allowedFramesPerSecond = 10...120
    /// How long a local interaction lifts the limit.
    public static let localBoost = 0.25
    /// A display tick can come a little early; a frame that is due within this is drawn.
    static let tolerance = 0.002

    /// 120 means no limit: no display is faster.
    public var framesPerSecond: Int {
        didSet { framesPerSecond = Self.clamped(framesPerSecond) }
    }
    private var lastDraw: Double?
    private var unlimitedUntil: Double?

    public init(framesPerSecond: Int = OutputFrameLimiter.defaultFramesPerSecond) {
        self.framesPerSecond = Self.clamped(framesPerSecond)
    }

    public static func clamped(_ value: Int) -> Int {
        min(max(value, allowedFramesPerSecond.lowerBound), allowedFramesPerSecond.upperBound)
    }

    public var isUnlimited: Bool { framesPerSecond >= Self.allowedFramesPerSecond.upperBound }

    /// A frame may be drawn at `time`.
    public func mayDraw(at time: Double) -> Bool {
        if isUnlimited { return true }
        if let unlimitedUntil, time < unlimitedUntil { return true }
        guard let lastDraw else { return true }
        return time - lastDraw >= 1 / Double(framesPerSecond) - Self.tolerance
    }

    /// A frame was drawn at `time`.
    public mutating func didDraw(at time: Double) {
        lastDraw = time
    }

    /// The user did something on the device at `time`.
    public mutating func localInteraction(at time: Double) {
        unlimitedUntil = time + Self.localBoost
    }
}
