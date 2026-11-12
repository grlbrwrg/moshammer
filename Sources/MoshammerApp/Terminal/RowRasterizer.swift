#if canImport(UIKit)
import CoreText
import SessionKit
import TerminalCore
import UIKit

/// `0xRRGGBBAA`.
typealias PackedColor = UInt32

extension TerminalColor {
    var packed: PackedColor {
        UInt32(r) << 24 | UInt32(g) << 16 | UInt32(b) << 8 | 0xFF
    }
}

/// Draws one terminal row into a bitmap with CoreText and CoreGraphics.
///
/// Everything is in device pixels with y pointing up (a plain bitmap
/// context), so CoreText needs no flipping and every cell origin is a whole
/// pixel.
///
/// How text is drawn:
/// - **Fast path** — a cell with one scalar that the terminal font has a
///   glyph for: the glyph id comes from a per-face cache, and consecutive
///   cells with the same face and colour are batched into one
///   `CTFontDrawGlyphs` call with an explicit position per glyph (the cell
///   origin). No layout runs, and the grid cannot drift.
/// - **Fallback path** — everything else (emoji, CJK, symbols the font lacks,
///   grapheme clusters): one `CTLine` per cluster, cached by text and face,
///   drawn at the cell origin. CoreText's cascade picks the fallback font
///   (colour emoji included). A line wider than its cells is scaled down to
///   fit, a narrower one is centred, so fallback fonts never shift the grid.
/// - **Procedural** — box drawing, block elements and Powerline separators
///   are drawn from `BoxDrawingGeometry`, so they tile without gaps.
@MainActor
final class RowRasterizer {
    let fonts: TerminalFontSet
    private(set) var widthPx: Int

    private var context: CGContext?
    private var asciiGlyphs: [[CGGlyph]] = []
    private var glyphCaches: [[UInt32: CGGlyph]] = Array(repeating: [:], count: 4)
    private var fallbackLines: [FallbackKey: FallbackLine] = [:]
    private var boxOps: [UInt32: [BoxDrawingOp]] = [:]

    // The pending glyph run of the fast path.
    private var runGlyphs: [CGGlyph] = []
    private var runPositions: [CGPoint] = []
    private var runVariant = 0
    private var runColor: PackedColor = 0

    private struct FallbackKey: Hashable {
        var text: String
        var variant: Int
    }

    private struct FallbackLine {
        var line: CTLine
        var width: CGFloat
    }

    private static let maxFallbackLines = 4096

    init(fonts: TerminalFontSet, widthPx: Int) {
        self.fonts = fonts
        self.widthPx = 0
        runGlyphs.reserveCapacity(256)
        runPositions.reserveCapacity(256)

        var characters = (0..<128).map { UniChar($0) }
        for font in fonts.fonts {
            var glyphs = [CGGlyph](repeating: 0, count: 128)
            // Returns false when some characters (the control codes) have no
            // glyph; the ones that exist are still filled in.
            _ = CTFontGetGlyphsForCharacters(font, &characters, &glyphs, 128)
            asciiGlyphs.append(glyphs)
        }
        setWidth(widthPx)
    }

    /// Sets the row width in pixels (the view width, not just the columns, so
    /// the margin right of the last column is painted too).
    func setWidth(_ newWidth: Int) {
        let newWidth = max(1, newWidth)
        guard newWidth != widthPx || context == nil else { return }
        widthPx = newWidth
        // BGRX: opaque, and the pixel format Core Animation uses natively.
        let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        context = CGContext(
            data: nil, width: newWidth, height: fonts.metrics.cellHeightPx, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo)
        if let context {
            context.setShouldAntialias(true)
            // LCD-style smoothing does not exist on iOS; leaving it on only
            // makes glyphs heavier.
            context.setShouldSmoothFonts(false)
            context.textMatrix = .identity
        }
    }

    // MARK: Hashing

    /// A hash of everything that determines how a row looks. Rows with equal
    /// hashes share one cached image.
    func hash(of cells: [TerminalCell], seed: Int) -> Int {
        var hasher = Hasher()
        hasher.combine(seed)
        hasher.combine(cells.count)
        for cell in cells {
            if cell.text.isEmpty, cell.background == nil, cell.attributes.isEmpty, cell.underline == .none {
                hasher.combine(UInt8(0))
                continue
            }
            hasher.combine(UInt8(1))
            hasher.combine(cell.text)
            hasher.combine(cell.foreground)
            hasher.combine(cell.background)
            hasher.combine(cell.underlineColor)
            hasher.combine(cell.attributes.rawValue)
            hasher.combine(Self.code(cell.underline) << 4 | Self.code(cell.width))
        }
        return hasher.finalize()
    }

    private static func code(_ width: TerminalCell.Width) -> UInt8 {
        switch width {
        case .narrow: 0
        case .wide: 1
        case .spacerTail: 2
        case .spacerHead: 3
        }
    }

    private static func code(_ underline: TerminalCell.Underline) -> UInt8 {
        switch underline {
        case .none: 0
        case .single: 1
        case .double: 2
        case .curly: 3
        case .dotted: 4
        case .dashed: 5
        }
    }

    // MARK: Drawing

    /// Draws a row and returns it as an image of `widthPx` × cell height.
    func rasterize(
        cells: [TerminalCell], defaultForeground: TerminalColor, defaultBackground: TerminalColor
    ) -> CGImage? {
        guard let context else { return nil }
        let cellWidth = fonts.metrics.cellWidthPx
        let cellHeight = fonts.metrics.cellHeightPx
        let baseline = CGFloat(fonts.metrics.baselinePx)
        let defaultFg = defaultForeground.packed
        let defaultBg = defaultBackground.packed

        // Backgrounds: the whole row in the default colour, then runs of
        // cells with another colour.
        setFill(defaultBg, in: context)
        context.fill(CGRect(x: 0, y: 0, width: widthPx, height: cellHeight))
        var runStart = 0
        var runBackground = defaultBg
        for (index, cell) in cells.enumerated() {
            let background = Self.colors(of: cell, defaultFg, defaultBg).background
            if background != runBackground {
                fillBackground(runBackground, from: runStart, to: index, defaultBg, in: context)
                runStart = index
                runBackground = background
            }
        }
        fillBackground(runBackground, from: runStart, to: cells.count, defaultBg, in: context)

        // Text and decorations.
        for (index, cell) in cells.enumerated() {
            if cell.width == .spacerTail || cell.width == .spacerHead { continue }
            let hasDecoration =
                cell.underline != .none || !cell.attributes.isDisjoint(with: [.strikethrough, .overline])
            if cell.text.isEmpty, !hasDecoration { continue }

            let (foreground, background) = Self.colors(of: cell, defaultFg, defaultBg)
            let span = cell.width == .wide ? 2 : 1
            let x = index * cellWidth

            if hasDecoration {
                flushRun(in: context)
                drawDecorations(of: cell, x: x, width: span * cellWidth, foreground: foreground, in: context)
            }
            if cell.text.isEmpty || cell.attributes.contains(.invisible) { continue }

            var variant = 0
            if cell.attributes.contains(.bold) { variant |= TerminalFontSet.Variant.bold.rawValue }
            if cell.attributes.contains(.italic) { variant |= TerminalFontSet.Variant.italic.rawValue }

            var scalars = cell.text.unicodeScalars.makeIterator()
            guard let first = scalars.next() else { continue }
            if scalars.next() == nil {
                let value = first.value
                if value == 0x20 { continue }
                if BoxDrawingGeometry.covers(value) {
                    flushRun(in: context)
                    drawBox(value, x: x, foreground: foreground, background: background, in: context)
                    continue
                }
                let glyph = glyph(for: value, variant: variant)
                if glyph != 0 {
                    if variant != runVariant || foreground != runColor { flushRun(in: context) }
                    runVariant = variant
                    runColor = foreground
                    runGlyphs.append(glyph)
                    runPositions.append(CGPoint(x: CGFloat(x), y: baseline))
                    continue
                }
            }
            flushRun(in: context)
            drawFallback(
                cell.text, variant: variant, x: CGFloat(x), width: CGFloat(span * cellWidth), baseline: baseline,
                foreground: foreground, in: context)
        }
        flushRun(in: context)
        return context.makeImage()
    }

    /// The image of a block cursor: the cell's glyph in `textColor` on
    /// `cursorColor`, one or two cells wide.
    func rasterizeCursor(
        cell: TerminalCell, wide: Bool, textColor: TerminalColor, cursorColor: TerminalColor
    ) -> CGImage? {
        var cell = cell
        cell.foreground = textColor
        cell.background = cursorColor
        cell.underlineColor = nil
        cell.attributes.subtract([.inverse, .faint])
        var cells = [cell]
        if wide { cells.append(TerminalCell(width: .spacerTail, background: cursorColor)) }
        let image = rasterize(cells: cells, defaultForeground: textColor, defaultBackground: cursorColor)
        let width = min(widthPx, cells.count * fonts.metrics.cellWidthPx)
        return image?.cropping(to: CGRect(x: 0, y: 0, width: width, height: fonts.metrics.cellHeightPx))
    }

    // MARK: Self-check

    /// Device diagnosis for the debug HUD: draws a plain row, then a row of
    /// fallback glyphs, then the plain row again, and compares the two plain
    /// images. They differ when drawing state leaks from the fallback path
    /// into the glyph runs (text drawn away from its cells). Uses a rasterizer
    /// of its own, so no cache of the live one is touched.
    static func glyphPlacementIsStable(fonts: TerminalFontSet) -> Bool {
        let rasterizer = RowRasterizer(fonts: fonts, widthPx: fonts.metrics.cellWidthPx * 16)
        let white = TerminalColor(rgb: 0xFFFFFF)
        let black = TerminalColor(rgb: 0x000000)
        func pixels(_ texts: [String]) -> Data? {
            let cells = texts.map { text -> TerminalCell in
                var cell = TerminalCell()
                cell.text = text
                return cell
            }
            let image = rasterizer.rasterize(cells: cells, defaultForeground: white, defaultBackground: black)
            return image?.dataProvider?.data as Data?
        }
        let plain = ["M", "", "x", "", "", "", "", "", "", "", "", "", "g"]
        // Symbols terminal fonts usually lack, and an emoji (never in the font).
        let fallback = ["", "", "", "\u{2714}", "", "\u{25CF}", "", "\u{273B}", "", "\u{23FA}", "", "\u{1F600}"]
        guard let before = pixels(plain), pixels(fallback) != nil, let after = pixels(plain) else { return true }
        return before == after
    }

    // MARK: Colours

    /// The colours a cell is drawn with: defaults filled in, inverse and
    /// faint applied.
    private static func colors(
        of cell: TerminalCell, _ defaultFg: PackedColor, _ defaultBg: PackedColor
    ) -> (foreground: PackedColor, background: PackedColor) {
        var foreground = cell.foreground?.packed ?? defaultFg
        var background = cell.background?.packed ?? defaultBg
        if cell.attributes.contains(.inverse) { swap(&foreground, &background) }
        if cell.attributes.contains(.faint) { foreground = (foreground & 0xFFFF_FF00) | 0x80 }
        return (foreground, background)
    }

    private static func components(_ color: PackedColor) -> (CGFloat, CGFloat, CGFloat, CGFloat) {
        (
            CGFloat((color >> 24) & 0xFF) / 255, CGFloat((color >> 16) & 0xFF) / 255,
            CGFloat((color >> 8) & 0xFF) / 255, CGFloat(color & 0xFF) / 255
        )
    }

    private func setFill(_ color: PackedColor, in context: CGContext) {
        let (r, g, b, a) = Self.components(color)
        context.setFillColor(red: r, green: g, blue: b, alpha: a)
    }

    private func setStroke(_ color: PackedColor, in context: CGContext) {
        let (r, g, b, a) = Self.components(color)
        context.setStrokeColor(red: r, green: g, blue: b, alpha: a)
    }

    private func fillBackground(
        _ color: PackedColor, from start: Int, to end: Int, _ defaultBg: PackedColor, in context: CGContext
    ) {
        guard end > start, color != defaultBg else { return }
        let cellWidth = fonts.metrics.cellWidthPx
        setFill(color, in: context)
        context.fill(
            CGRect(
                x: start * cellWidth, y: 0, width: (end - start) * cellWidth, height: fonts.metrics.cellHeightPx))
    }

    // MARK: Glyph runs (fast path)

    private func glyph(for scalar: UInt32, variant: Int) -> CGGlyph {
        if scalar < 128 { return asciiGlyphs[variant][Int(scalar)] }
        if let cached = glyphCaches[variant][scalar] { return cached }
        var glyph: CGGlyph = 0
        // Outside the BMP (emoji and the like) always takes the fallback path.
        if scalar <= 0xFFFF {
            var character = UniChar(scalar)
            if !CTFontGetGlyphsForCharacters(fonts.fonts[variant], &character, &glyph, 1) { glyph = 0 }
        }
        glyphCaches[variant][scalar] = glyph
        return glyph
    }

    private func flushRun(in context: CGContext) {
        guard !runGlyphs.isEmpty else { return }
        setFill(runColor, in: context)
        // The positions are in text space: a text position left behind by an
        // earlier `CTLineDraw` (the fallback path) would shift the whole run.
        context.textMatrix = .identity
        CTFontDrawGlyphs(fonts.fonts[runVariant], runGlyphs, runPositions, runGlyphs.count, context)
        runGlyphs.removeAll(keepingCapacity: true)
        runPositions.removeAll(keepingCapacity: true)
    }

    // MARK: Fallback path

    private func fallbackLine(_ text: String, variant: Int) -> FallbackLine {
        let key = FallbackKey(text: text, variant: variant)
        if let cached = fallbackLines[key] { return cached }
        if fallbackLines.count >= Self.maxFallbackLines { fallbackLines.removeAll(keepingCapacity: true) }
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): fonts.fonts[variant],
            // Take the colour from the context, so one line serves every colour.
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let entry = FallbackLine(line: line, width: CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
        fallbackLines[key] = entry
        return entry
    }

    private func drawFallback(
        _ text: String, variant: Int, x: CGFloat, width: CGFloat, baseline: CGFloat, foreground: PackedColor,
        in context: CGContext
    ) {
        let entry = fallbackLine(text, variant: variant)
        setFill(foreground, in: context)
        context.textMatrix = .identity
        if entry.width > width + 0.5 {
            // Too wide for its cells: shrink, keeping the baseline.
            let scale = width / entry.width
            context.saveGState()
            context.translateBy(x: x, y: baseline)
            context.scaleBy(x: scale, y: scale)
            context.textPosition = .zero
            CTLineDraw(entry.line, context)
            context.restoreGState()
        } else {
            context.textPosition = CGPoint(x: x + ((width - entry.width) / 2).rounded(.down), y: baseline)
            CTLineDraw(entry.line, context)
        }
        // The text matrix is not part of the saved graphics state, and the
        // context is reused for every row: leave nothing behind.
        context.textMatrix = .identity
    }

    // MARK: Decorations

    private func drawDecorations(
        of cell: TerminalCell, x: Int, width: Int, foreground: PackedColor, in context: CGContext
    ) {
        let thickness = fonts.lineThicknessPx
        let baseline = fonts.metrics.baselinePx
        let height = fonts.metrics.cellHeightPx

        if cell.underline != .none {
            var color = cell.underlineColor?.packed ?? foreground
            if cell.attributes.contains(.faint) { color = (color & 0xFFFF_FF00) | 0x80 }
            setFill(color, in: context)
            // Bottom edge of the line, kept inside the cell.
            let y = max(0, baseline - fonts.underlineOffsetPx - thickness)
            switch cell.underline {
            case .none:
                break
            case .single:
                context.fill(CGRect(x: x, y: y, width: width, height: thickness))
            case .double:
                let lower = max(0, y - thickness)
                context.fill(CGRect(x: x, y: lower, width: width, height: thickness))
                context.fill(CGRect(x: x, y: lower + 2 * thickness, width: width, height: thickness))
            case .dotted:
                var dot = x
                while dot < x + width {
                    context.fill(CGRect(x: dot, y: y, width: min(thickness, x + width - dot), height: thickness))
                    dot += 2 * thickness
                }
            case .dashed:
                let cellWidth = fonts.metrics.cellWidthPx
                var dash = x
                while dash < x + width {
                    context.fill(CGRect(x: dash, y: y, width: cellWidth * 2 / 3, height: thickness))
                    dash += cellWidth
                }
            case .curly:
                // One full wave per cell, so neighbouring cells join.
                setStroke(color, in: context)
                context.setLineWidth(CGFloat(thickness))
                let amplitude = CGFloat(thickness)
                let middle = max(amplitude + CGFloat(thickness) / 2, CGFloat(y) + CGFloat(thickness) / 2)
                let cellWidth = CGFloat(fonts.metrics.cellWidthPx)
                var start = CGFloat(x)
                context.beginPath()
                context.move(to: CGPoint(x: start, y: middle))
                while start < CGFloat(x + width) {
                    context.addCurve(
                        to: CGPoint(x: start + cellWidth / 2, y: middle),
                        control1: CGPoint(x: start + cellWidth / 6, y: middle + amplitude * 1.5),
                        control2: CGPoint(x: start + cellWidth / 3, y: middle + amplitude * 1.5))
                    context.addCurve(
                        to: CGPoint(x: start + cellWidth, y: middle),
                        control1: CGPoint(x: start + cellWidth * 2 / 3, y: middle - amplitude * 1.5),
                        control2: CGPoint(x: start + cellWidth * 5 / 6, y: middle - amplitude * 1.5))
                    start += cellWidth
                }
                context.strokePath()
            }
        }
        if cell.attributes.contains(.strikethrough) {
            setFill(foreground, in: context)
            context.fill(
                CGRect(x: x, y: baseline + fonts.strikethroughOffsetPx, width: width, height: thickness))
        }
        if cell.attributes.contains(.overline) {
            setFill(foreground, in: context)
            context.fill(CGRect(x: x, y: height - thickness, width: width, height: thickness))
        }
    }

    // MARK: Box drawing

    private func drawBox(
        _ scalar: UInt32, x: Int, foreground: PackedColor, background: PackedColor, in context: CGContext
    ) {
        let cellWidth = fonts.metrics.cellWidthPx
        let cellHeight = fonts.metrics.cellHeightPx
        let ops: [BoxDrawingOp]
        if let cached = boxOps[scalar] {
            ops = cached
        } else {
            ops = BoxDrawingGeometry.ops(for: scalar, cellWidth: cellWidth, cellHeight: cellHeight) ?? []
            boxOps[scalar] = ops
        }

        let left = CGFloat(x)
        let right = CGFloat(x + cellWidth)
        let top = CGFloat(cellHeight)
        let cellRect = CGRect(x: x, y: 0, width: cellWidth, height: cellHeight)
        // Geometry is y-down from the cell's top-left; the context is y-up.
        func rect(_ r: PixelRect) -> CGRect {
            CGRect(x: x + r.x, y: cellHeight - r.y - r.height, width: r.width, height: r.height)
        }

        for op in ops {
            switch op {
            case .fill(let r):
                setFill(foreground, in: context)
                context.fill(rect(r))
            case .erase(let r):
                setFill(background, in: context)
                context.fill(rect(r))
            case .shade(let opacity):
                let alpha = UInt32((Double(foreground & 0xFF) * opacity).rounded())
                setFill((foreground & 0xFFFF_FF00) | alpha, in: context)
                context.fill(cellRect)
            case .roundedCorner(let horizontal, let vertical, let centerX, let centerY, let lineWidth):
                let center = CGPoint(x: left + CGFloat(centerX), y: top - CGFloat(centerY))
                let verticalEnd = CGPoint(x: center.x, y: vertical == .up ? top : 0)
                let horizontalEnd = CGPoint(x: horizontal == .left ? left : right, y: center.y)
                let radius = min(
                    abs(verticalEnd.y - center.y), abs(horizontalEnd.x - center.x),
                    CGFloat(min(cellWidth, cellHeight)) / 2)
                setStroke(foreground, in: context)
                context.setLineWidth(CGFloat(lineWidth))
                context.setLineCap(.butt)
                context.beginPath()
                context.move(to: verticalEnd)
                context.addArc(tangent1End: center, tangent2End: horizontalEnd, radius: radius)
                context.addLine(to: horizontalEnd)
                context.strokePath()
            case .diagonal(let risesToRight, let lineWidth):
                context.saveGState()
                context.clip(to: cellRect)
                setStroke(foreground, in: context)
                context.setLineWidth(CGFloat(lineWidth))
                context.beginPath()
                context.move(to: CGPoint(x: left, y: risesToRight ? 0 : top))
                context.addLine(to: CGPoint(x: right, y: risesToRight ? top : 0))
                context.strokePath()
                context.restoreGState()
            case .triangle(let pointsRight):
                setFill(foreground, in: context)
                context.beginPath()
                context.move(to: CGPoint(x: pointsRight ? left : right, y: 0))
                context.addLine(to: CGPoint(x: pointsRight ? left : right, y: top))
                context.addLine(to: CGPoint(x: pointsRight ? right : left, y: top / 2))
                context.closePath()
                context.fillPath()
            case .chevron(let pointsRight, let lineWidth):
                context.saveGState()
                context.clip(to: cellRect)
                setStroke(foreground, in: context)
                context.setLineWidth(CGFloat(lineWidth))
                context.setLineJoin(.miter)
                context.beginPath()
                context.move(to: CGPoint(x: pointsRight ? left : right, y: 0))
                context.addLine(to: CGPoint(x: pointsRight ? right : left, y: top / 2))
                context.addLine(to: CGPoint(x: pointsRight ? left : right, y: top))
                context.strokePath()
                context.restoreGState()
            }
        }
    }
}
#endif
