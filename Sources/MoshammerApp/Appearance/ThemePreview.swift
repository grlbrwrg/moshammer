#if canImport(UIKit)
import MoshammerConfig
import SessionKit
import SwiftUI
import TerminalCore
import UIKit

/// A small terminal showing a theme: prompt, the 16 colours, bold/italic/underline, box
/// drawing, an emoji and wide characters.
///
/// It is drawn by the terminal's own `RowRasterizer` and `TerminalFontSet`, with hand-made
/// cells instead of an engine, so fonts, cell metrics, box drawing and colours are exactly
/// what a session shows.
struct ThemePreview: UIViewRepresentable {
    let theme: Theme

    func makeUIView(context: Context) -> ThemePreviewView {
        let view = ThemePreviewView()
        view.theme = theme
        return view
    }

    func updateUIView(_ view: ThemePreviewView, context: Context) {
        if view.theme != theme {
            view.theme = theme
            view.invalidateIntrinsicContentSize()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ThemePreviewView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 320, height: uiView.contentHeight)
    }
}

@MainActor
final class ThemePreviewView: UIView {
    var theme: Theme? {
        didSet { if theme != oldValue { rebuild() } }
    }

    private static let padding: CGFloat = 8
    private var rowLayers: [CALayer] = []
    private let cursorLayer = CALayer()
    private var rasterizer: RowRasterizer?
    private var rows: [[TerminalCell]] = []
    private var colors: TerminalThemeColors?
    private var drawnWidth: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        clipsToBounds = true
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        accessibilityLabel = "Theme preview"
        layer.addSublayer(cursorLayer)
        cursorLayer.zPosition = 1
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Rows plus padding, for the current font.
    var contentHeight: CGFloat {
        let cell = rasterizer?.fonts.metrics.cellHeight ?? 16
        return CGFloat(max(rows.count, 1)) * cell + 2 * Self.padding
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: contentHeight)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.width != drawnWidth { draw() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { rebuild() }
    }

    /// New theme: fonts and sample cells. A theme whose colours do not parse (half-typed hex)
    /// keeps the last good colours.
    private func rebuild() {
        guard let theme else { return }
        let scale = window?.screen.scale ?? max(1, traitCollection.displayScale)
        let fonts = TerminalFontSet(
            choice: TerminalFontChoice(family: theme.fontFamily),
            pointSize: CGFloat(FontSizing.quantize(theme.fontSize)), scale: scale)
        rasterizer = RowRasterizer(fonts: fonts, widthPx: 1)
        if let parsed = TerminalThemeColors(theme: theme), parsed.palette != nil { colors = parsed }
        rows = Self.sample(palette: colors?.palette ?? [])
        drawnWidth = 0
        setNeedsLayout()
    }

    private func draw() {
        guard let rasterizer, bounds.width > 2 * Self.padding else { return }
        drawnWidth = bounds.width
        let metrics = rasterizer.fonts.metrics
        let foreground = colors?.foreground ?? TerminalTheme.foreground
        let background = colors?.background ?? TerminalTheme.background
        backgroundColor = UIColor(background)

        let width = bounds.width - 2 * Self.padding
        rasterizer.setWidth(Int((width * metrics.scale).rounded(.down)))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        while rowLayers.count > rows.count { rowLayers.removeLast().removeFromSuperlayer() }
        while rowLayers.count < rows.count {
            let row = CALayer()
            row.isOpaque = true
            row.magnificationFilter = .nearest
            row.minificationFilter = .nearest
            layer.addSublayer(row)
            rowLayers.append(row)
        }
        let rowWidth = CGFloat(rasterizer.widthPx) / metrics.scale
        for (index, cells) in rows.enumerated() {
            let rowLayer = rowLayers[index]
            rowLayer.contentsScale = metrics.scale
            rowLayer.frame = CGRect(
                x: Self.padding, y: Self.padding + CGFloat(index) * metrics.cellHeight, width: rowWidth,
                height: metrics.cellHeight)
            rowLayer.contents = rasterizer.rasterize(
                cells: cells, defaultForeground: foreground, defaultBackground: background)
        }

        // A block cursor after the prompt of the first row.
        let cursorColumn = rows.first?.count ?? 0
        let cursor = colors?.cursor ?? foreground
        cursorLayer.contentsScale = metrics.scale
        cursorLayer.frame = CGRect(
            x: Self.padding + CGFloat(cursorColumn) * metrics.cellWidth, y: Self.padding, width: metrics.cellWidth,
            height: metrics.cellHeight)
        cursorLayer.backgroundColor = UIColor(cursor).cgColor
        cursorLayer.isHidden = CGFloat(cursorColumn + 1) * metrics.cellWidth > rowWidth
        CATransaction.commit()
    }

    // MARK: Sample content

    private static func cells(
        _ text: String, foreground: TerminalColor? = nil, background: TerminalColor? = nil,
        attributes: TerminalCell.Attributes = [], underline: TerminalCell.Underline = .none, wide: Bool = false
    ) -> [TerminalCell] {
        text.flatMap { character -> [TerminalCell] in
            let cell = TerminalCell(
                text: String(character), width: wide ? .wide : .narrow, foreground: foreground,
                background: background, underline: underline, attributes: attributes)
            return wide ? [cell, TerminalCell(width: .spacerTail, background: background)] : [cell]
        }
    }

    private static func sample(palette: [TerminalColor]) -> [[TerminalCell]] {
        func color(_ index: Int) -> TerminalColor? { palette.indices.contains(index) ? palette[index] : nil }
        var rows: [[TerminalCell]] = []

        // Prompt.
        rows.append(
            cells("alice@devbox", foreground: color(2), attributes: .bold) + cells(":")
                + cells("~/src", foreground: color(4), attributes: .bold) + cells("$ ls "))

        // The 16 colours: as text on the default background, then as backgrounds.
        var names: [TerminalCell] = []
        var normal: [TerminalCell] = []
        var bright: [TerminalCell] = []
        for index in 0..<8 {
            names += cells("ab", foreground: color(index)) + cells("AB", foreground: color(index + 8), attributes: .bold)
            normal += cells("    ", background: color(index))
            bright += cells("    ", background: color(index + 8))
        }
        rows.append(names)
        rows.append(normal)
        rows.append(bright)

        // Styles.
        rows.append(
            cells("normal ") + cells("bold", attributes: .bold) + cells(" ") + cells("italic", attributes: .italic)
                + cells(" ") + cells("both", attributes: [.bold, .italic]) + cells(" ")
                + cells("under", underline: .single) + cells(" ") + cells("curly", underline: .curly))

        // Box drawing and blocks (drawn procedurally), a Powerline separator, wide characters.
        rows.append(cells("┌──┬──┐ ╭──╮ ░▒▓█ ") + cells("\u{E0B0}", foreground: color(4)) + cells(" 0O 1lI"))
        rows.append(
            cells("└──┴──┘ ╰──╯ ") + cells("🙂", wide: true) + cells(" ") + cells("漢字", wide: true)
                + cells(" é ≠ → λ"))
        return rows
    }
}
#endif
