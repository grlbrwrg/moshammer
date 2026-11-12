import TerminalCore

/// The four keys of the arrow pad, in the order the pad's items and frames are listed.
public enum ArrowPadKey: Int, CaseIterable, Hashable, Sendable {
    case up, left, down, right

    /// The text on the key, as on the arrow buttons of a key bar.
    public var label: String {
        switch self {
        case .up: "↑"
        case .left: "←"
        case .down: "↓"
        case .right: "→"
        }
    }

    public var key: KeyEvent.Key {
        switch self {
        case .up: .arrowUp
        case .left: .arrowLeft
        case .down: .arrowDown
        case .right: .arrowRight
        }
    }

    /// Shown on the pad's button when the config gives it neither a usable symbol nor a label.
    public static let fallbackButtonLabel = "✥"
}

/// A rectangle in points. `SessionKit` has no CoreGraphics, and the pad's geometry is tested
/// on Linux.
public struct PadRect: Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }

    public func contains(x px: Double, y py: Double) -> Bool {
        px >= x && px < maxX && py >= y && py < maxY
    }

    /// Grown by `amount` on every side (shrunk for a negative amount).
    public func expanded(by amount: Double) -> PadRect {
        PadRect(x: x - amount, y: y - amount, width: width + 2 * amount, height: height + 2 * amount)
    }

    public func union(_ other: PadRect) -> PadRect {
        let left = min(x, other.x)
        let top = min(y, other.y)
        return PadRect(x: left, y: top, width: max(maxX, other.maxX) - left, height: max(maxY, other.maxY) - top)
    }
}

/// Geometry of the arrow pad that floats above the key bar. Pure, so it is tested on Linux;
/// the view only applies the frames.
///
/// The keys form an inverted T, like the arrow cluster of a keyboard: ↑ above ↓, with ← and →
/// beside ↓. It is two rows high instead of the three of a cross, so it covers less of the
/// terminal. Where even that does not fit above the bar (landscape with the keyboard up), the
/// keys form one row, ← ↑ ↓ →.
public struct ArrowPadLayout: Hashable, Sendable {
    /// Key size: at least the 44 pt touch-target guidance in both directions.
    public var keyWidth = 48.0
    public var keyHeight = 44.0
    public var spacing = 4.0
    /// Backing around the keys.
    public var padding = 5.0
    /// Between the pad and the top of the key bar.
    public var gap = 6.0
    /// Closest the pad comes to the left and right ends of the space it may use.
    public var edgeMargin = 4.0
    /// How far outside a key a sliding finger still counts as on it.
    public var slideSlop = 8.0

    public init() {}

    public enum Arrangement: Hashable, Sendable {
        case invertedT
        case row
    }

    public struct Result: Hashable, Sendable {
        public var arrangement: Arrangement
        public var width: Double
        public var height: Double
        /// The keys' frames inside the pad, indexed by `ArrowPadKey.rawValue`.
        public var keys: [PadRect]
        /// The opaque backing behind the keys: one rectangle for a row, two for the inverted T
        /// (so the corners beside ↑ stay free, for the eye and for touches).
        public var panels: [PadRect]

        public func frame(of key: ArrowPadKey) -> PadRect { keys[key.rawValue] }

        /// True where the pad takes touches: on its backing. Everything else belongs to the
        /// terminal underneath.
        public func contains(x: Double, y: Double) -> Bool {
            panels.contains { $0.contains(x: x, y: y) }
        }
    }

    /// Height the pad needs above the bar, including the gap.
    public func requiredHeight(_ arrangement: Arrangement) -> Double {
        let rows = arrangement == .invertedT ? 2.0 : 1.0
        return rows * keyHeight + (rows - 1) * spacing + 2 * padding + gap
    }

    /// The inverted T when there is room for it between `availableHeight` (top of the usable
    /// area to the top of the bar) and the bar, otherwise one row.
    public func arrangement(availableHeight: Double) -> Arrangement {
        availableHeight >= requiredHeight(.invertedT) ? .invertedT : .row
    }

    public func layout(_ arrangement: Arrangement) -> Result {
        func cell(column: Int, row: Int) -> PadRect {
            PadRect(
                x: padding + Double(column) * (keyWidth + spacing), y: padding + Double(row) * (keyHeight + spacing),
                width: keyWidth, height: keyHeight)
        }
        func width(columns: Int) -> Double {
            Double(columns) * keyWidth + Double(columns - 1) * spacing + 2 * padding
        }
        switch arrangement {
        case .invertedT:
            let up = cell(column: 1, row: 0)
            let left = cell(column: 0, row: 1)
            let down = cell(column: 1, row: 1)
            let right = cell(column: 2, row: 1)
            return Result(
                arrangement: arrangement, width: width(columns: 3), height: 2 * keyHeight + spacing + 2 * padding,
                keys: [up, left, down, right],
                panels: [up.expanded(by: padding), left.union(right).expanded(by: padding)])
        case .row:
            let left = cell(column: 0, row: 0)
            let up = cell(column: 1, row: 0)
            let down = cell(column: 2, row: 0)
            let right = cell(column: 3, row: 0)
            return Result(
                arrangement: arrangement, width: width(columns: 4), height: keyHeight + 2 * padding,
                keys: [up, left, down, right], panels: [left.union(right).expanded(by: padding)])
        }
    }

    /// The x of the pad's left edge: centred over the button that opened it (`anchorMidX`),
    /// moved inwards where it would leave `minX…maxX` (the screen without its side insets).
    /// A pad wider than that space is centred in it.
    public func originX(anchorMidX: Double, padWidth: Double, minX: Double, maxX: Double) -> Double {
        let low = minX + edgeMargin
        let high = maxX - edgeMargin - padWidth
        guard high >= low else { return ((minX + maxX - padWidth) / 2).rounded() }
        return min(max((anchorMidX - padWidth / 2).rounded(), low), high)
    }

    /// The key under a finger that slid onto the pad (pad coordinates): the key whose frame,
    /// grown by `slideSlop`, holds the point; between two keys, the nearer one.
    public func key(atX x: Double, y: Double, in result: Result) -> ArrowPadKey? {
        var best: (key: ArrowPadKey, distance: Double)?
        for key in ArrowPadKey.allCases {
            let frame = result.frame(of: key)
            guard frame.expanded(by: slideSlop).contains(x: x, y: y) else { continue }
            let dx = x - frame.midX
            let dy = y - frame.midY
            let distance = dx * dx + dy * dy
            if best == nil || distance < best!.distance { best = (key, distance) }
        }
        return best?.key
    }

    /// Whether a finger that went down on the pad's button has started the press-and-slide
    /// shortcut: it moved up by `threshold` or more, and more up than sideways. A sideways
    /// drag stays what it is on the bar, a scroll.
    public static func isSlideUp(dx: Double, dy: Double, threshold: Double = 12) -> Bool {
        dy <= -threshold && -dy > abs(dx)
    }
}
