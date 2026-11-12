/// A rectangle in whole pixels, relative to the top-left corner of a cell,
/// y pointing down.
public struct PixelRect: Equatable, Sendable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var isEmpty: Bool { width <= 0 || height <= 0 }
}

/// One drawing step of a procedurally drawn cell. Steps are applied in order.
/// Coordinates are cell-local pixels, y pointing down.
public enum BoxDrawingOp: Equatable, Sendable {
    public enum Horizontal: Equatable, Sendable { case left, right }
    public enum Vertical: Equatable, Sendable { case up, down }

    /// Fill with the foreground colour.
    case fill(PixelRect)
    /// Fill with the cell's background colour (the gap of a double line).
    case erase(PixelRect)
    /// Fill the whole cell with the foreground colour at this opacity (shades).
    case shade(Double)
    /// A light line from the `vertical` edge to the `horizontal` edge through a
    /// quarter circle around the given centre (╭ ╮ ╯ ╰). The centre is the
    /// middle of the light line bands, so the ends meet straight lines.
    case roundedCorner(
        horizontal: Horizontal, vertical: Vertical, centerX: Double, centerY: Double, lineWidth: Int)
    /// A corner-to-corner line: ╱ rises to the right, ╲ falls.
    case diagonal(risesToRight: Bool, lineWidth: Int)
    /// Powerline solid arrow filling the cell height (U+E0B0, U+E0B2).
    case triangle(pointsRight: Bool)
    /// Powerline thin arrow (U+E0B1, U+E0B3).
    case chevron(pointsRight: Bool, lineWidth: Int)
}

/// Geometry for the characters the renderer draws itself instead of taking
/// them from a font, so that they tile without gaps at any cell size:
/// box drawing (U+2500–U+257F), block elements (U+2580–U+259F) and the four
/// common Powerline separators (U+E0B0–U+E0B3).
///
/// Everything is computed in whole pixels from the cell size. The guarantee
/// that makes frames tile: for every line character, the pixels on each cell
/// edge are exactly the band of that arm's weight (light, heavy or double),
/// and that band depends only on the cell size. Two neighbours whose arms
/// have the same weight therefore always meet (tested for every character).
///
/// Platform-independent so it is tested on Linux; the app's CoreText renderer
/// turns the ops into CoreGraphics calls.
public enum BoxDrawingGeometry {
    public static func covers(_ scalar: UInt32) -> Bool {
        (0x2500...0x259F).contains(scalar) || (0xE0B0...0xE0B3).contains(scalar)
    }

    /// The width of a light line for a cell width, in pixels.
    public static func lightLineWidth(cellWidth: Int) -> Int {
        max(1, (cellWidth + 4) / 8)
    }

    /// The ops for `scalar` in a cell of the given pixel size, or `nil` when
    /// the character is not drawn procedurally.
    public static func ops(for scalar: UInt32, cellWidth: Int, cellHeight: Int) -> [BoxDrawingOp]? {
        guard cellWidth > 0, cellHeight > 0 else { return nil }
        let t = lightLineWidth(cellWidth: cellWidth)
        switch scalar {
        case 0x2500...0x257F:
            let code = armTable[Int(scalar - 0x2500)]
            if code != special {
                return lineOps(
                    left: Int(code >> 12) & 0xF, right: Int(code >> 8) & 0xF, up: Int(code >> 4) & 0xF,
                    down: Int(code) & 0xF, width: cellWidth, height: cellHeight, light: t)
            }
            return specialOps(scalar, width: cellWidth, height: cellHeight, light: t)
        case 0x2580...0x259F:
            return blockOps(scalar, width: cellWidth, height: cellHeight)
        case 0xE0B0: return [.triangle(pointsRight: true)]
        case 0xE0B1: return [.chevron(pointsRight: true, lineWidth: t)]
        case 0xE0B2: return [.triangle(pointsRight: false)]
        case 0xE0B3: return [.chevron(pointsRight: false, lineWidth: t)]
        default:
            return nil
        }
    }

    // MARK: Lines

    /// Arm weights of a line character, for tests: 0 none, 1 light, 2 heavy,
    /// 3 double. `nil` for characters without straight arms to the edges.
    static func arms(of scalar: UInt32) -> (left: Int, right: Int, up: Int, down: Int)? {
        guard (0x2500...0x257F).contains(scalar) else { return nil }
        let code = armTable[Int(scalar - 0x2500)]
        guard code != special else { return nil }
        return (Int(code >> 12) & 0xF, Int(code >> 8) & 0xF, Int(code >> 4) & 0xF, Int(code) & 0xF)
    }

    /// The pixels `[lo, hi)` a line of `weight` occupies across an axis of
    /// `length` pixels. A double line is this band minus the light band.
    static func band(weight: Int, length: Int, light t: Int) -> Range<Int> {
        let lightLow = (length - t) / 2
        let thickness = [0, t, 2 * t, 3 * t][weight]
        let low = lightLow - (thickness - t) / 2
        return low..<(low + thickness)
    }

    private static let special: UInt16 = 0xFFFF

    /// U+2500…U+257F as 0xLRUD nibbles (left, right, up, down arm weights).
    private static let armTable: [UInt16] = [
        // 2500
        0x1100, 0x2200, 0x0011, 0x0022, special, special, special, special,
        special, special, special, special, 0x0101, 0x0201, 0x0102, 0x0202,
        // 2510
        0x1001, 0x2001, 0x1002, 0x2002, 0x0110, 0x0210, 0x0120, 0x0220,
        0x1010, 0x2010, 0x1020, 0x2020, 0x0111, 0x0211, 0x0121, 0x0112,
        // 2520
        0x0122, 0x0221, 0x0212, 0x0222, 0x1011, 0x2011, 0x1021, 0x1012,
        0x1022, 0x2021, 0x2012, 0x2022, 0x1101, 0x2101, 0x1201, 0x2201,
        // 2530
        0x1102, 0x2102, 0x1202, 0x2202, 0x1110, 0x2110, 0x1210, 0x2210,
        0x1120, 0x2120, 0x1220, 0x2220, 0x1111, 0x2111, 0x1211, 0x2211,
        // 2540
        0x1121, 0x1112, 0x1122, 0x2121, 0x1221, 0x2112, 0x1212, 0x2221,
        0x2212, 0x2122, 0x1222, 0x2222, special, special, special, special,
        // 2550
        0x3300, 0x0033, 0x0301, 0x0103, 0x0303, 0x3001, 0x1003, 0x3003,
        0x0310, 0x0130, 0x0330, 0x3010, 0x1030, 0x3030, 0x0311, 0x0133,
        // 2560
        0x0333, 0x3011, 0x1033, 0x3033, 0x3301, 0x1103, 0x3303, 0x3310,
        0x1130, 0x3330, 0x3311, 0x1133, 0x3333, special, special, special,
        // 2570
        special, special, special, special, 0x1000, 0x0010, 0x0100, 0x0001,
        0x2000, 0x0020, 0x0200, 0x0002, 0x1200, 0x0012, 0x2100, 0x0021,
    ]

    private static func lineOps(
        left l: Int, right r: Int, up u: Int, down d: Int, width w: Int, height h: Int, light t: Int
    ) -> [BoxDrawingOp] {
        let lightX = band(weight: 1, length: w, light: t)
        let lightY = band(weight: 1, length: h, light: t)
        let midX = w / 2
        let midY = h / 2
        // The widest perpendicular line an arm has to reach across.
        let verticalBand = band(weight: max(u, d), length: w, light: t)
        let horizontalBand = band(weight: max(l, r), length: h, light: t)

        /// Where an arm ends near the centre. `towardsLow` is true for the
        /// left and up arms (they run from 0 to the result).
        func innerEnd(
            weight: Int, opposite: Int, perpendicularA: Int, perpendicularB: Int, mid: Int,
            lightBand: Range<Int>, perpendicularBand: Range<Int>, towardsLow: Bool
        ) -> Int {
            if opposite > 0 || (perpendicularA == 0 && perpendicularB == 0) { return mid }
            if weight != 3, perpendicularA == 3, perpendicularB == 3 {
                // A single line meeting a double line that runs through: stop
                // at the near line.
                return towardsLow ? lightBand.lowerBound : lightBand.upperBound
            }
            // A corner or the stem of a tee: reach the far edge of the
            // perpendicular line, which makes corners square.
            return towardsLow ? perpendicularBand.upperBound : perpendicularBand.lowerBound
        }

        struct Arm {
            var weight: Int
            var rect: PixelRect
            var gap: PixelRect
        }
        var arms: [Arm] = []

        if l > 0 {
            let end = innerEnd(
                weight: l, opposite: r, perpendicularA: u, perpendicularB: d, mid: midX, lightBand: lightX,
                perpendicularBand: verticalBand, towardsLow: true)
            let rows = band(weight: l, length: h, light: t)
            arms.append(
                Arm(
                    weight: l, rect: PixelRect(x: 0, y: rows.lowerBound, width: end, height: rows.count),
                    gap: PixelRect(x: 0, y: lightY.lowerBound, width: lightX.upperBound, height: t)))
        }
        if r > 0 {
            let start = innerEnd(
                weight: r, opposite: l, perpendicularA: u, perpendicularB: d, mid: midX, lightBand: lightX,
                perpendicularBand: verticalBand, towardsLow: false)
            let rows = band(weight: r, length: h, light: t)
            arms.append(
                Arm(
                    weight: r, rect: PixelRect(x: start, y: rows.lowerBound, width: w - start, height: rows.count),
                    gap: PixelRect(
                        x: lightX.lowerBound, y: lightY.lowerBound, width: w - lightX.lowerBound, height: t)))
        }
        if u > 0 {
            let end = innerEnd(
                weight: u, opposite: d, perpendicularA: l, perpendicularB: r, mid: midY, lightBand: lightY,
                perpendicularBand: horizontalBand, towardsLow: true)
            let columns = band(weight: u, length: w, light: t)
            arms.append(
                Arm(
                    weight: u, rect: PixelRect(x: columns.lowerBound, y: 0, width: columns.count, height: end),
                    gap: PixelRect(x: lightX.lowerBound, y: 0, width: t, height: lightY.upperBound)))
        }
        if d > 0 {
            let start = innerEnd(
                weight: d, opposite: u, perpendicularA: l, perpendicularB: r, mid: midY, lightBand: lightY,
                perpendicularBand: horizontalBand, towardsLow: false)
            let columns = band(weight: d, length: w, light: t)
            arms.append(
                Arm(
                    weight: d,
                    rect: PixelRect(x: columns.lowerBound, y: start, width: columns.count, height: h - start),
                    gap: PixelRect(
                        x: lightX.lowerBound, y: lightY.lowerBound, width: t, height: h - lightY.lowerBound)))
        }

        // Double arms are drawn as one thick line with the middle erased;
        // single arms go on top, so they close or cross the gap as needed.
        var ops: [BoxDrawingOp] = []
        for arm in arms where arm.weight == 3 { ops.append(.fill(arm.rect)) }
        for arm in arms where arm.weight == 3 { ops.append(.erase(arm.gap)) }
        for arm in arms where arm.weight != 3 { ops.append(.fill(arm.rect)) }
        return ops.filter {
            switch $0 {
            case .fill(let rect), .erase(let rect): !rect.isEmpty
            default: true
            }
        }
    }

    private static func specialOps(_ scalar: UInt32, width w: Int, height h: Int, light t: Int) -> [BoxDrawingOp]? {
        switch scalar {
        // Dashed lines: (segments, horizontal, heavy).
        case 0x2504: return dashes(3, horizontal: true, heavy: false, w, h, t)
        case 0x2505: return dashes(3, horizontal: true, heavy: true, w, h, t)
        case 0x2506: return dashes(3, horizontal: false, heavy: false, w, h, t)
        case 0x2507: return dashes(3, horizontal: false, heavy: true, w, h, t)
        case 0x2508: return dashes(4, horizontal: true, heavy: false, w, h, t)
        case 0x2509: return dashes(4, horizontal: true, heavy: true, w, h, t)
        case 0x250A: return dashes(4, horizontal: false, heavy: false, w, h, t)
        case 0x250B: return dashes(4, horizontal: false, heavy: true, w, h, t)
        case 0x254C: return dashes(2, horizontal: true, heavy: false, w, h, t)
        case 0x254D: return dashes(2, horizontal: true, heavy: true, w, h, t)
        case 0x254E: return dashes(2, horizontal: false, heavy: false, w, h, t)
        case 0x254F: return dashes(2, horizontal: false, heavy: true, w, h, t)
        // Rounded corners.
        case 0x256D: return [corner(.right, .down, w, h, t)]
        case 0x256E: return [corner(.left, .down, w, h, t)]
        case 0x256F: return [corner(.left, .up, w, h, t)]
        case 0x2570: return [corner(.right, .up, w, h, t)]
        // Diagonals.
        case 0x2571: return [.diagonal(risesToRight: true, lineWidth: t)]
        case 0x2572: return [.diagonal(risesToRight: false, lineWidth: t)]
        case 0x2573: return [.diagonal(risesToRight: true, lineWidth: t), .diagonal(risesToRight: false, lineWidth: t)]
        default: return nil
        }
    }

    private static func corner(
        _ horizontal: BoxDrawingOp.Horizontal, _ vertical: BoxDrawingOp.Vertical, _ w: Int, _ h: Int, _ t: Int
    ) -> BoxDrawingOp {
        let lightX = band(weight: 1, length: w, light: t)
        let lightY = band(weight: 1, length: h, light: t)
        return .roundedCorner(
            horizontal: horizontal, vertical: vertical,
            centerX: Double(lightX.lowerBound) + Double(t) / 2, centerY: Double(lightY.lowerBound) + Double(t) / 2,
            lineWidth: t)
    }

    private static func dashes(
        _ count: Int, horizontal: Bool, heavy: Bool, _ w: Int, _ h: Int, _ t: Int
    ) -> [BoxDrawingOp] {
        let length = horizontal ? w : h
        let across = band(weight: heavy ? 2 : 1, length: horizontal ? h : w, light: t)
        var ops: [BoxDrawingOp] = []
        for index in 0..<count {
            let start = index * length / count
            let end = (index + 1) * length / count
            let gap = max(1, (end - start) / 3)
            let low = start + gap / 2
            let high = end - (gap - gap / 2)
            guard high > low else { continue }
            ops.append(
                .fill(
                    horizontal
                        ? PixelRect(x: low, y: across.lowerBound, width: high - low, height: across.count)
                        : PixelRect(x: across.lowerBound, y: low, width: across.count, height: high - low)))
        }
        return ops
    }

    // MARK: Blocks

    /// `length * k / 8`, rounded.
    private static func eighth(_ k: Int, of length: Int) -> Int {
        (length * k + 4) / 8
    }

    private static func blockOps(_ scalar: UInt32, width w: Int, height h: Int) -> [BoxDrawingOp] {
        func rect(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> BoxDrawingOp {
            .fill(PixelRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))
        }
        let halfX = eighth(4, of: w)
        let halfY = eighth(4, of: h)
        let upperLeft = rect(0, 0, halfX, halfY)
        let upperRight = rect(halfX, 0, w, halfY)
        let lowerLeft = rect(0, halfY, halfX, h)
        let lowerRight = rect(halfX, halfY, w, h)

        switch scalar {
        case 0x2580: return [rect(0, 0, w, halfY)]
        case 0x2581...0x2588:
            // Lower one eighth … full block.
            let k = Int(scalar - 0x2580)
            return [rect(0, eighth(8 - k, of: h), w, h)]
        case 0x2589...0x258F:
            // Left seven eighths … left one eighth.
            let k = 8 - Int(scalar - 0x2588)
            return [rect(0, 0, eighth(k, of: w), h)]
        case 0x2590: return [rect(halfX, 0, w, h)]
        case 0x2591: return [.shade(0.25)]
        case 0x2592: return [.shade(0.5)]
        case 0x2593: return [.shade(0.75)]
        case 0x2594: return [rect(0, 0, w, eighth(1, of: h))]
        case 0x2595: return [rect(eighth(7, of: w), 0, w, h)]
        case 0x2596: return [lowerLeft]
        case 0x2597: return [lowerRight]
        case 0x2598: return [upperLeft]
        case 0x2599: return [upperLeft, lowerLeft, lowerRight]
        case 0x259A: return [upperLeft, lowerRight]
        case 0x259B: return [upperLeft, upperRight, lowerLeft]
        case 0x259C: return [upperLeft, upperRight, lowerRight]
        case 0x259D: return [upperRight]
        case 0x259E: return [upperRight, lowerLeft]
        case 0x259F: return [upperRight, lowerLeft, lowerRight]
        default: return []
        }
    }
}
