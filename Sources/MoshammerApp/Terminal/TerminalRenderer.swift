#if canImport(UIKit)
import MoshammerConfig
import QuartzCore
import TerminalCore
import UIKit

/// The cell grid in whole device pixels. Rows and columns sit on pixel
/// boundaries, so glyphs, backgrounds and box drawing never blur or leave
/// seams.
struct CellMetrics: Equatable {
    /// Device pixels per point.
    var scale: CGFloat
    var cellWidthPx: Int
    var cellHeightPx: Int
    /// The text baseline, in pixels above the bottom of the cell.
    var baselinePx: Int

    var cellWidth: CGFloat { CGFloat(cellWidthPx) / scale }
    var cellHeight: CGFloat { CGFloat(cellHeightPx) / scale }
}

/// What one display-link tick did.
struct RenderFrameResult {
    enum Outcome {
        /// Nothing changed; nothing was drawn.
        case idle
        /// The remote program holds rendering (synchronized output).
        case held
        case drew
    }

    var outcome: Outcome
    /// Rows the engine reported as changed.
    var dirtyRows = 0
    /// Rows that had to be drawn with CoreText (the rest came from the cache).
    var rasterizedRows = 0
}

/// The terminal's font family, as a theme's `font_family` names it: a bundled family, "Menlo",
/// "system", or any other name (tried as an installed font). `TerminalFontSet` resolves it.
struct TerminalFontChoice: Hashable {
    var family: String

    static let system = TerminalFontChoice(family: FontCatalog.systemName)
    static let menlo = TerminalFontChoice(family: FontCatalog.menloName)

    /// The families the pickers offer: the bundled fonts, Menlo and the system font.
    static let offered = FontCatalog.familyNames.map(TerminalFontChoice.init(family:))

    var displayName: String { FontCatalog.displayName(family) }
}

/// Draws a `TerminalRenderState` into a layer. The CoreText implementation is
/// the M1 spike; a Metal renderer would implement the same protocol.
@MainActor
protocol TerminalRenderer: AnyObject {
    /// The layer showing the terminal. The host view adds it as a sublayer
    /// and sets its frame.
    var layer: CALayer { get }
    var metrics: CellMetrics { get }

    /// Sets the font and the screen scale; drops everything cached.
    func configure(font: TerminalFontChoice, pointSize: CGFloat, scale: CGFloat)
    /// The grid that fits into a view of this size (points).
    func gridSize(fitting size: CGSize) -> TerminalSize
    /// The host view's size changed.
    func layout(size: CGSize)
    /// One frame: update the render state (honouring a render hold), redraw
    /// what changed, mark the state clean.
    func render(_ state: any TerminalRenderState) -> RenderFrameResult
    /// Redraw everything on the next frame.
    func invalidate()
}
#endif
