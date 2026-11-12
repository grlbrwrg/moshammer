import Testing

@testable import SessionKit

/// Applies fill/erase ops to a bitmap of one cell.
private struct CellBitmap {
    let width: Int
    let height: Int
    var pixels: [Bool]

    init(_ ops: [BoxDrawingOp], width: Int, height: Int) {
        self.width = width
        self.height = height
        pixels = [Bool](repeating: false, count: width * height)
        for op in ops {
            switch op {
            case .fill(let rect): set(rect, true)
            case .erase(let rect): set(rect, false)
            default: break
            }
        }
    }

    private mutating func set(_ rect: PixelRect, _ value: Bool) {
        precondition(rect.x >= 0 && rect.y >= 0 && rect.x + rect.width <= width && rect.y + rect.height <= height)
        for y in rect.y..<rect.y + rect.height {
            for x in rect.x..<rect.x + rect.width { pixels[y * width + x] = value }
        }
    }

    subscript(x: Int, y: Int) -> Bool { pixels[y * width + x] }

    var leftEdge: [Bool] { (0..<height).map { self[0, $0] } }
    var rightEdge: [Bool] { (0..<height).map { self[width - 1, $0] } }
    var topEdge: [Bool] { (0..<width).map { self[$0, 0] } }
    var bottomEdge: [Bool] { (0..<width).map { self[$0, height - 1] } }
    var filledCount: Int { pixels.count { $0 } }

    var art: String {
        (0..<height).map { y in (0..<width).map { self[$0, y] ? "#" : "." }.joined() }.joined(separator: "\n")
    }
}

/// The pixels an arm of `weight` must occupy on the cell edge it runs to.
private func expectedEdge(weight: Int, length: Int, light: Int) -> [Bool] {
    var edge = [Bool](repeating: false, count: length)
    guard weight > 0 else { return edge }
    for index in BoxDrawingGeometry.band(weight: weight, length: length, light: light) { edge[index] = true }
    if weight == 3 {
        for index in BoxDrawingGeometry.band(weight: 1, length: length, light: light) { edge[index] = false }
    }
    return edge
}

/// Typical cells: 13 pt at 3x and 2x, a few odd sizes, and a tiny one.
private let cellSizes = [(24, 51), (23, 48), (16, 34), (17, 35), (27, 57), (9, 19), (8, 16), (30, 63)]

@Suite struct BoxDrawingGeometryTests {
    @Test func coversTheProceduralRanges() {
        #expect(BoxDrawingGeometry.covers(0x2500))
        #expect(BoxDrawingGeometry.covers(0x259F))
        #expect(BoxDrawingGeometry.covers(0xE0B0))
        #expect(!BoxDrawingGeometry.covers(0x24FF))
        #expect(!BoxDrawingGeometry.covers(0x25A0))
        #expect(!BoxDrawingGeometry.covers(UInt32(UInt8(ascii: "-"))))
        for scalar in UInt32(0x2500)...0x259F {
            #expect(BoxDrawingGeometry.ops(for: scalar, cellWidth: 24, cellHeight: 51)?.isEmpty == false)
        }
        #expect(BoxDrawingGeometry.ops(for: 0x41, cellWidth: 24, cellHeight: 51) == nil)
        #expect(BoxDrawingGeometry.ops(for: 0x2500, cellWidth: 0, cellHeight: 0) == nil)
    }

    /// The tiling guarantee: on every cell edge a line character shows
    /// exactly the band of that arm's weight, so equal arms always meet.
    @Test func everyLineCharacterMeetsTheCellEdgesInItsBand() async throws {
        var checked = 0
        for (width, height) in cellSizes {
            await Task.yield()  // CPU-bound: let tests with deadlines run beside it.
            let light = BoxDrawingGeometry.lightLineWidth(cellWidth: width)
            for scalar in UInt32(0x2500)...0x257F {
                guard let arms = BoxDrawingGeometry.arms(of: scalar) else { continue }
                let ops = try #require(BoxDrawingGeometry.ops(for: scalar, cellWidth: width, cellHeight: height))
                let bitmap = CellBitmap(ops, width: width, height: height)
                let name = "U+\(String(scalar, radix: 16)) at \(width)x\(height)\n\(bitmap.art)"
                #expect(bitmap.leftEdge == expectedEdge(weight: arms.left, length: height, light: light), "\(name)")
                #expect(bitmap.rightEdge == expectedEdge(weight: arms.right, length: height, light: light), "\(name)")
                #expect(bitmap.topEdge == expectedEdge(weight: arms.up, length: width, light: light), "\(name)")
                #expect(bitmap.bottomEdge == expectedEdge(weight: arms.down, length: width, light: light), "\(name)")
                checked += 1
            }
        }
        #expect(checked == cellSizes.count * 109)
    }

    @Test func lineBandsAreInsideTheCellAndCentred() {
        for (width, height) in cellSizes {
            let light = BoxDrawingGeometry.lightLineWidth(cellWidth: width)
            for length in [width, height] {
                for weight in 1...3 {
                    let band = BoxDrawingGeometry.band(weight: weight, length: length, light: light)
                    #expect(band.lowerBound >= 0 && band.upperBound <= length)
                    // Off-centre by at most one pixel.
                    #expect(abs((band.lowerBound + band.upperBound) - length) <= 2)
                }
            }
        }
    }

    @Test func knownShapes() throws {
        // ┌ at 8x16 with a 1 px line: light lines at column 3 and row 7.
        let corner = CellBitmap(
            try #require(BoxDrawingGeometry.ops(for: 0x250C, cellWidth: 8, cellHeight: 16)), width: 8, height: 16)
        #expect(
            corner.art == """
                ........
                ........
                ........
                ........
                ........
                ........
                ........
                ...#####
                ...#....
                ...#....
                ...#....
                ...#....
                ...#....
                ...#....
                ...#....
                ...#....
                """)

        // ╔ at 9x12: outer and inner corner, gap of one line width.
        let double = CellBitmap(
            try #require(BoxDrawingGeometry.ops(for: 0x2554, cellWidth: 9, cellHeight: 12)), width: 9, height: 12)
        #expect(
            double.art == """
                .........
                .........
                .........
                .........
                ...######
                ...#.....
                ...#.####
                ...#.#...
                ...#.#...
                ...#.#...
                ...#.#...
                ...#.#...
                """)

        // ╟: the single arm stops at the near line and leaves the gap open.
        let tee = CellBitmap(
            try #require(BoxDrawingGeometry.ops(for: 0x255F, cellWidth: 9, cellHeight: 6)), width: 9, height: 6)
        #expect(
            tee.art == """
                ...#.#...
                ...#.#...
                ...#.####
                ...#.#...
                ...#.#...
                ...#.#...
                """)

        // ╪: the single vertical line crosses both horizontal lines.
        let cross = CellBitmap(
            try #require(BoxDrawingGeometry.ops(for: 0x256A, cellWidth: 9, cellHeight: 7)), width: 9, height: 7)
        #expect(
            cross.art == """
                ....#....
                ....#....
                #########
                ....#....
                #########
                ....#....
                ....#....
                """)
    }

    @Test func dashedLinesStayInTheirBandAndHaveGaps() throws {
        for (width, height) in cellSizes {
            let light = BoxDrawingGeometry.lightLineWidth(cellWidth: width)
            // ┄ (three light dashes) and ┇ (three heavy dashes, vertical).
            let horizontal = CellBitmap(
                try #require(BoxDrawingGeometry.ops(for: 0x2504, cellWidth: width, cellHeight: height)),
                width: width, height: height)
            let band = BoxDrawingGeometry.band(weight: 1, length: height, light: light)
            let row = (0..<width).map { horizontal[$0, band.lowerBound] }
            #expect(row.contains(true) && row.contains(false))
            #expect(horizontal.filledCount == row.count { $0 } * light)

            let vertical = CellBitmap(
                try #require(BoxDrawingGeometry.ops(for: 0x2507, cellWidth: width, cellHeight: height)),
                width: width, height: height)
            let column = BoxDrawingGeometry.band(weight: 2, length: width, light: light)
            let cells = (0..<height).map { vertical[column.lowerBound, $0] }
            #expect(cells.contains(true) && cells.contains(false))
            #expect(vertical.filledCount == cells.count { $0 } * column.count)
        }
    }

    @Test func roundedCornersAndDiagonals() {
        let ops = BoxDrawingGeometry.ops(for: 0x256D, cellWidth: 24, cellHeight: 51)
        // Light line: 3 px, band 10..<13 horizontally and 24..<27 vertically.
        #expect(
            ops == [.roundedCorner(horizontal: .right, vertical: .down, centerX: 11.5, centerY: 25.5, lineWidth: 3)])
        #expect(
            BoxDrawingGeometry.ops(for: 0x256F, cellWidth: 24, cellHeight: 51)
                == [.roundedCorner(horizontal: .left, vertical: .up, centerX: 11.5, centerY: 25.5, lineWidth: 3)])
        #expect(BoxDrawingGeometry.ops(for: 0x2573, cellWidth: 24, cellHeight: 51)?.count == 2)
    }

    @Test func blocksPartitionTheCell() throws {
        for (width, height) in cellSizes {
            func bitmap(_ scalar: UInt32) throws -> CellBitmap {
                CellBitmap(
                    try #require(BoxDrawingGeometry.ops(for: scalar, cellWidth: width, cellHeight: height)),
                    width: width, height: height)
            }
            let full = try bitmap(0x2588)
            #expect(full.filledCount == width * height)

            // Complementary pairs cover the cell exactly once.
            for (a, b) in [(0x2580, 0x2584), (0x258C, 0x2590), (0x259A, 0x259E), (0x2596, 0x259C), (0x2598, 0x259F)] {
                let first = try bitmap(UInt32(a))
                let second = try bitmap(UInt32(b))
                #expect(zip(first.pixels, second.pixels).allSatisfy { $0 != $1 }, "U+\(String(a, radix: 16))")
            }

            // Lower eighths grow from the bottom, left eighths from the left.
            var previous = 0
            for scalar in UInt32(0x2581)...0x2588 {
                let block = try bitmap(scalar)
                #expect(block.filledCount > previous)
                #expect(block.bottomEdge.allSatisfy { $0 })
                previous = block.filledCount
            }
            previous = width * height + 1
            for scalar in UInt32(0x2589)...0x258F {
                let block = try bitmap(scalar)
                #expect(block.filledCount < previous && block.filledCount > 0)
                #expect(block.leftEdge.allSatisfy { $0 })
                previous = block.filledCount
            }
            #expect(try bitmap(0x2594).topEdge.allSatisfy { $0 })
            #expect(try bitmap(0x2595).rightEdge.allSatisfy { $0 })
        }
        #expect(BoxDrawingGeometry.ops(for: 0x2592, cellWidth: 8, cellHeight: 16) == [.shade(0.5)])
    }

    @Test func powerlineSeparators() {
        #expect(BoxDrawingGeometry.ops(for: 0xE0B0, cellWidth: 24, cellHeight: 51) == [.triangle(pointsRight: true)])
        #expect(BoxDrawingGeometry.ops(for: 0xE0B2, cellWidth: 24, cellHeight: 51) == [.triangle(pointsRight: false)])
        #expect(
            BoxDrawingGeometry.ops(for: 0xE0B1, cellWidth: 24, cellHeight: 51)
                == [.chevron(pointsRight: true, lineWidth: 3)])
    }
}
