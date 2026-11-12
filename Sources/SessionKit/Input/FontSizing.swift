import MoshammerConfig

/// Terminal font sizes: the steps and limits of the stepper, the options menu and the pinch.
public enum FontSizing {
    /// Sizes move in half points.
    public static let step = 0.5
    /// What a pinch (and the options menu) can reach. A theme file may say anything in
    /// `Theme.fontSizeRange`; such a size is used as it is until the user changes it.
    public static let pinchRange: ClosedRange<Double> = 8...28

    /// `size` on the half-point grid, within `range`.
    public static func quantize(_ size: Double, in range: ClosedRange<Double> = Theme.fontSizeRange) -> Double {
        guard size.isFinite else { return range.lowerBound }
        let snapped = (size / step).rounded() * step
        return min(max(snapped, range.lowerBound), range.upperBound)
    }

    /// The size a session starts with: the theme's, on the grid.
    public static func sessionSize(for theme: Theme) -> Double {
        quantize(theme.fontSize)
    }

    /// The size during a pinch: the size when it began times the finger scale, on the grid,
    /// within the pinch range. A start size outside that range (from a hand-edited theme) can
    /// only move towards it.
    public static func pinched(from start: Double, scale: Double) -> Double {
        guard scale.isFinite, scale > 0 else { return start }
        let lower = min(start, pinchRange.lowerBound)
        let upper = max(start, pinchRange.upperBound)
        return quantize(start * scale, in: lower...upper)
    }

    /// One step up or down (the options menu), within the pinch range.
    public static func stepped(_ size: Double, by steps: Int) -> Double {
        let lower = min(size, pinchRange.lowerBound)
        let upper = max(size, pinchRange.upperBound)
        return quantize(size + Double(steps) * 1.0, in: lower...upper)
    }

    /// "13 pt", "13.5 pt".
    public static func label(_ size: Double) -> String {
        size == size.rounded() ? "\(Int(size)) pt" : "\(size) pt"
    }
}
