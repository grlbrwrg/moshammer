#if canImport(UIKit)
import QuartzCore
import SessionKit
import TerminalCore
import UIKit

/// The selection as it is drawn (ADR 0016): a translucent highlight above the row layers
/// and the two handles above that. Nothing here touches the renderer: a selection never
/// rasterises a row, and the row cache stays valid. The geometry comes from
/// `TerminalCore.SelectionLayout`; this class only turns it into paths.
///
/// The layers are updated when the selection or the grid changes, not per frame.
@MainActor
final class SelectionOverlay {
    /// Added to the terminal view's layer, right above the renderer's.
    let layer = CALayer()

    private let highlight = CAShapeLayer()
    private let startHandle = CAShapeLayer()
    private let endHandle = CAShapeLayer()

    var tint = SelectionTint(themeSelection: nil, background: TerminalColor(rgb: 0x000000)) {
        didSet { if tint != oldValue { applyTint() } }
    }

    private static let noActions: [String: any CAAction] = [
        "path": NSNull(), "fillColor": NSNull(), "hidden": NSNull(), "position": NSNull(), "bounds": NSNull(),
        "onOrderIn": NSNull(), "onOrderOut": NSNull(), "sublayers": NSNull(),
    ]

    init() {
        layer.actions = Self.noActions
        layer.isHidden = true
        for shape in [highlight, startHandle, endHandle] {
            shape.actions = Self.noActions
            layer.addSublayer(shape)
        }
        // The system's selection-handle blue, readable on dark and light themes.
        let handleColor = UIColor.systemBlue.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)).cgColor
        startHandle.fillColor = handleColor
        endHandle.fillColor = handleColor
        applyTint()
    }

    private func applyTint() {
        highlight.fillColor = UIColor(tint.color).withAlphaComponent(CGFloat(tint.opacity)).cgColor
    }

    /// Shows `selection` (viewport cells), or nothing.
    func update(selection: TerminalSelection?, layout: SelectionLayout) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard let selection else {
            layer.isHidden = true
            highlight.path = nil
            startHandle.path = nil
            endHandle.path = nil
            return
        }
        layer.isHidden = false

        let path = CGMutablePath()
        for rect in layout.rects(for: selection) {
            path.addRect(CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height))
        }
        highlight.path = path
        startHandle.path = handlePath(.start, selection: selection, layout: layout)
        endHandle.path = handlePath(.end, selection: selection, layout: layout)
    }

    /// A lollipop: a stem along the cell's edge and a knob at its outer end.
    private func handlePath(_ end: SelectionEnd, selection: TerminalSelection, layout: SelectionLayout) -> CGPath? {
        guard let stem = layout.handleStem(end, of: selection), let knob = layout.handleKnob(end, of: selection)
        else { return nil }
        let path = CGMutablePath()
        let stemWidth = 2.0
        path.addRect(CGRect(x: stem.x - stemWidth / 2, y: stem.top, width: stemWidth, height: stem.bottom - stem.top))
        let radius = layout.knobRadius
        // The view clips: in the first row the start's knob would be cut off above the grid,
        // in the last row the end's below it. There the knob goes to the stem's other end.
        // (Only the drawing: the touch target is around the stem either way.)
        var knobY = knob.y
        if knobY - radius < 0 { knobY = stem.bottom + radius }
        if knobY + radius > Double(layer.bounds.height), stem.top - radius >= radius { knobY = stem.top - radius }
        path.addEllipse(in: CGRect(x: knob.x - radius, y: knobY - radius, width: 2 * radius, height: 2 * radius))
        return path
    }
}
#endif
