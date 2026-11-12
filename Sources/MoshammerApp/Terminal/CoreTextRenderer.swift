#if canImport(UIKit)
import CoreText
import QuartzCore
import TerminalCore
import UIKit

/// The CoreText renderer of the M1 spike.
///
/// ## Strategy: one layer per row, images cached by row content
///
/// Every terminal row is its own opaque `CALayer`. A dirty row is drawn into
/// a bitmap by `RowRasterizer` and the resulting `CGImage` becomes the
/// layer's `contents`. Images are cached by a hash of the row's content.
///
/// Why this and not one view with `setNeedsDisplay(rect)` per dirty row:
/// - UIKit merges the invalid rects of one view into their bounding box, so
///   a changed status line plus a changed prompt would redraw everything in
///   between. With row layers, the work is exactly the dirty rows.
/// - A single backing store for the whole screen is re-uploaded to the
///   render server when any part changes. A row layer is ~1 % of that.
/// - Scrolling output is the hot path (`seq`, `cat`, streaming answers):
///   every row moves, so every row is dirty, but almost all of them were
///   drawn in the previous frame at another position. The content cache
///   turns that into reassigning existing images to other layers; only the
///   new lines run through CoreText. The same cache makes spinners and
///   alternating screens (Zellij tab switches) nearly free.
/// - Drawing happens synchronously in the display-link callback, so the
///   frame time in the HUD is the real CoreText cost.
///
/// The cursor is a separate layer on top, so moving it never redraws a row.
@MainActor
final class CoreTextRenderer: TerminalRenderer {
    let layer = CALayer()

    private var rasterizer: RowRasterizer
    private var viewSize = CGSize.zero

    private var rowLayers: [CALayer] = []
    /// The content hash each row layer currently shows.
    private var rowHashes: [Int?] = []
    /// The cells of each row at its last visit (for the cursor's glyph).
    private var rowCells: [[TerminalCell]] = []
    private let cursorLayer = CALayer()

    private struct CachedRow {
        var image: CGImage
        var lastUsedFrame: Int
    }

    private var cache: [Int: CachedRow] = [:]
    private var frame = 0
    private var needsFullRedraw = true
    private var lastSize = TerminalSize(cols: 0, rows: 0)
    private var lastCursor: TerminalCursor?
    private var lastDefaults: (foreground: TerminalColor, background: TerminalColor, cursor: TerminalColor?)?
    /// Changes whenever cached images become invalid as a whole.
    private var cacheSeed = 0
    /// The glyph placement self-check, done once per font configuration.
    private var placementCheck: (seed: Int, stable: Bool)?

    var metrics: CellMetrics { rasterizer.fonts.metrics }

    init(font: TerminalFontChoice, pointSize: CGFloat, scale: CGFloat) {
        rasterizer = RowRasterizer(
            fonts: TerminalFontSet(choice: font, pointSize: pointSize, scale: scale), widthPx: 1)
        layer.masksToBounds = true
        layer.isOpaque = true
        layer.actions = Self.noActions
        cursorLayer.actions = Self.noActions
        cursorLayer.isHidden = true
        cursorLayer.zPosition = 1
        cursorLayer.contentsScale = scale
        layer.addSublayer(cursorLayer)
    }

    /// Row layers never animate.
    private static let noActions: [String: any CAAction] = [
        "contents": NSNull(), "position": NSNull(), "bounds": NSNull(), "hidden": NSNull(),
        "backgroundColor": NSNull(), "borderColor": NSNull(), "borderWidth": NSNull(), "onOrderIn": NSNull(),
        "onOrderOut": NSNull(), "sublayers": NSNull(),
    ]

    func configure(font: TerminalFontChoice, pointSize: CGFloat, scale: CGFloat) {
        rasterizer = RowRasterizer(
            fonts: TerminalFontSet(choice: font, pointSize: pointSize, scale: scale), widthPx: rowWidthPx(scale: scale))
        cursorLayer.contentsScale = scale
        dropCache()
        layoutRows()
    }

    func gridSize(fitting size: CGSize) -> TerminalSize {
        let metrics = self.metrics
        let cols = Int((size.width * metrics.scale + 0.01) / CGFloat(metrics.cellWidthPx))
        let rows = Int((size.height * metrics.scale + 0.01) / CGFloat(metrics.cellHeightPx))
        return TerminalSize(cols: max(2, cols), rows: max(1, rows))
    }

    func layout(size: CGSize) {
        guard size != viewSize else { return }
        viewSize = size
        let width = rowWidthPx(scale: metrics.scale)
        if width != rasterizer.widthPx {
            rasterizer.setWidth(width)
            dropCache()
        }
        layoutRows()
    }

    func invalidate() {
        needsFullRedraw = true
    }

    private func rowWidthPx(scale: CGFloat) -> Int {
        max(1, Int((viewSize.width * scale).rounded(.up)))
    }

    private func dropCache() {
        cache.removeAll()
        cacheSeed &+= 1
        for index in rowHashes.indices { rowHashes[index] = nil }
        lastCursor = nil
        needsFullRedraw = true
    }

    // MARK: Layers

    private func layoutRows() {
        let metrics = self.metrics
        let width = CGFloat(rasterizer.widthPx) / metrics.scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, rowLayer) in rowLayers.enumerated() {
            rowLayer.contentsScale = metrics.scale
            rowLayer.frame = CGRect(
                x: 0, y: CGFloat(index) * metrics.cellHeight, width: width, height: metrics.cellHeight)
        }
        CATransaction.commit()
    }

    private func setRowCount(_ count: Int) {
        guard count != rowLayers.count else { return }
        while rowLayers.count > count {
            rowLayers.removeLast().removeFromSuperlayer()
            rowHashes.removeLast()
            rowCells.removeLast()
        }
        while rowLayers.count < count {
            let rowLayer = CALayer()
            rowLayer.isOpaque = true
            rowLayer.actions = Self.noActions
            // Frames are whole pixels and images match them 1:1.
            rowLayer.magnificationFilter = .nearest
            rowLayer.minificationFilter = .nearest
            layer.addSublayer(rowLayer)
            rowLayers.append(rowLayer)
            rowHashes.append(nil)
            rowCells.append([])
        }
        layoutRows()
    }

    // MARK: Frame

    func render(_ state: any TerminalRenderState) -> RenderFrameResult {
        guard state.update() == .updated else { return RenderFrameResult(outcome: .held) }

        let colors = state.colors
        let cursor = state.cursor
        let defaultsChanged =
            lastDefaults.map {
                $0.foreground != colors.foreground || $0.background != colors.background || $0.cursor != colors.cursor
            } ?? true
        let sizeChanged = state.size != lastSize
        let dirty = state.dirty
        if dirty == .none, !needsFullRedraw, !defaultsChanged, !sizeChanged, cursor == lastCursor {
            return RenderFrameResult(outcome: .idle)
        }

        frame += 1
        var result = RenderFrameResult(outcome: .drew)
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if defaultsChanged {
            // Default colours are baked into the images.
            lastDefaults = (colors.foreground, colors.background, colors.cursor)
            dropCache()
            layer.backgroundColor = UIColor(colors.background).cgColor
        }
        if sizeChanged {
            lastSize = state.size
            setRowCount(state.size.rows)
            needsFullRedraw = true
        }

        let full = needsFullRedraw || dirty == .full
        var cursorRowTouched = full
        let cursorRow = cursor.position?.row
        let seed = cacheSeed
        state.forEachRow(dirtyOnly: !full) { row in
            guard row.y < rowLayers.count else { return }
            result.dirtyRows += 1
            if row.y == cursorRow { cursorRowTouched = true }
            rowCells[row.y] = row.cells

            let hash = rasterizer.hash(of: row.cells, seed: seed)
            if rowHashes[row.y] == hash { return }
            let image: CGImage
            if let cached = cache[hash] {
                image = cached.image
                cache[hash]?.lastUsedFrame = frame
            } else {
                guard
                    let drawn = rasterizer.rasterize(
                        cells: row.cells, defaultForeground: colors.foreground, defaultBackground: colors.background)
                else { return }
                image = drawn
                cache[hash] = CachedRow(image: drawn, lastUsedFrame: frame)
                result.rasterizedRows += 1
            }
            rowLayers[row.y].contents = image
            rowHashes[row.y] = hash
        }

        if cursorRowTouched || cursor != lastCursor {
            updateCursor(cursor, colors: colors)
            lastCursor = cursor
        }
        CATransaction.commit()

        needsFullRedraw = false
        state.markClean()
        trimCache()
        return result
    }

    private func trimCache() {
        let limit = max(96, rowLayers.count * 2)
        guard cache.count > limit else { return }
        // Drop the least recently used half. Images on screen stay alive
        // through their layers and are simply drawn again if they return.
        let frames = cache.values.map(\.lastUsedFrame).sorted()
        let cutoff = frames[frames.count / 2]
        cache = cache.filter { $0.value.lastUsedFrame > cutoff }
    }

    // MARK: Cursor

    /// For the debug HUD: the cursor of the last drawn frame as the render
    /// state reported it, and where the cursor layer actually is, in cells.
    /// Coordinates only, never terminal content.
    var cursorDebugDescription: String {
        guard let cursor = lastCursor else { return "state - " }
        let metrics = self.metrics
        let style =
            switch cursor.style {
            case .block: "block"
            case .hollowBlock: "hollow"
            case .bar: "bar"
            case .underline: "under"
            }
        let state =
            cursor.position.map { "\($0.column),\($0.row)" } ?? "off"
        let flags = (cursor.isVisible ? "" : " hid") + (cursor.isOnWideTail ? " tail" : "")
        let frame = cursorLayer.frame
        let layer =
            cursorLayer.isHidden
            ? "hidden"
            : String(
                format: "%.2f,%.2f w%.2f", frame.minX / metrics.cellWidth, frame.minY / metrics.cellHeight,
                frame.width / metrics.cellWidth)
        return "state \(state) \(style)\(flags) layer \(layer)"
    }

    /// For the debug HUD: what the rasterizer really draws with, the grid of
    /// the last drawn frame, and whether glyph runs stay on their cells after
    /// fallback glyphs were drawn (see `RowRasterizer.glyphPlacementIsStable`).
    /// Geometry only, never terminal content.
    var geometryDebugDescription: String {
        let fonts = rasterizer.fonts
        let font = fonts.fonts[0]
        if placementCheck?.seed != cacheSeed {
            placementCheck = (cacheSeed, RowRasterizer.glyphPlacementIsStable(fonts: fonts))
        }
        return String(
            format: "raster %@ %.0f px%@, drawn %dx%d, row %d px, glyphs %@",
            CTFontCopyPostScriptName(font) as String, CTFontGetSize(font), fonts.usedFallback ? " (fallback)" : "",
            lastSize.cols, lastSize.rows, rasterizer.widthPx,
            placementCheck?.stable == false ? "DRIFT" : "on cells")
    }

    private func updateCursor(_ cursor: TerminalCursor, colors: TerminalRenderColors) {
        guard cursor.isVisible, let position = cursor.position, position.row < rowCells.count else {
            cursorLayer.isHidden = true
            return
        }
        let metrics = self.metrics
        let cells = rowCells[position.row]
        var column = position.column
        if cursor.isOnWideTail, column > 0 { column -= 1 }
        let cell = column < cells.count ? cells[column] : TerminalCell()
        let wide = cell.width == .wide
        let color = colors.cursor ?? colors.foreground
        let cgColor = UIColor(color).cgColor

        let origin = CGPoint(x: CGFloat(column) * metrics.cellWidth, y: CGFloat(position.row) * metrics.cellHeight)
        let width = metrics.cellWidth * (wide ? 2 : 1)
        let thickness = max(1, (metrics.scale * 2).rounded()) / metrics.scale

        cursorLayer.isHidden = false
        cursorLayer.contents = nil
        cursorLayer.backgroundColor = nil
        cursorLayer.borderWidth = 0
        switch cursor.style {
        case .block:
            cursorLayer.frame = CGRect(origin: origin, size: CGSize(width: width, height: metrics.cellHeight))
            if let image = rasterizer.rasterizeCursor(
                cell: cell, wide: wide, textColor: colors.background, cursorColor: color)
            {
                cursorLayer.contents = image
            } else {
                cursorLayer.backgroundColor = cgColor
            }
        case .hollowBlock:
            cursorLayer.frame = CGRect(origin: origin, size: CGSize(width: width, height: metrics.cellHeight))
            cursorLayer.borderColor = cgColor
            cursorLayer.borderWidth = 1 / metrics.scale * max(1, (metrics.scale / 2).rounded())
        case .bar:
            cursorLayer.frame = CGRect(origin: origin, size: CGSize(width: thickness, height: metrics.cellHeight))
            cursorLayer.backgroundColor = cgColor
        case .underline:
            cursorLayer.frame = CGRect(
                x: origin.x, y: origin.y + metrics.cellHeight - thickness, width: width, height: thickness)
            cursorLayer.backgroundColor = cgColor
        }
    }
}

extension UIColor {
    convenience init(_ color: TerminalColor) {
        self.init(
            red: CGFloat(color.r) / 255, green: CGFloat(color.g) / 255, blue: CGFloat(color.b) / 255, alpha: 1)
    }
}
#endif
