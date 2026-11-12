import TerminalCore

/// The "scrolled" chip over the terminal while the local scrollback is showing older output.
public struct ScrollbackIndicator: Hashable, Sendable {
    /// Rows between the bottom of the viewport and the live screen's last row; 0 at the bottom.
    public var rowsFromBottom: Int

    public init(scrollbar: TerminalScrollbar) {
        rowsFromBottom = max(0, scrollbar.totalRows - (scrollbar.offset + scrollbar.visibleRows))
    }

    public var isVisible: Bool { rowsFromBottom > 0 }

    /// "↓ 42 lines": tapping jumps to the bottom.
    public var label: String {
        rowsFromBottom == 1 ? "↓ 1 line" : "↓ \(rowsFromBottom) lines"
    }

    /// Whether these effects are user input that should bring the viewport back to the live
    /// screen: anything that writes to the remote program. Sticky-modifier changes and the
    /// like do not, and neither does output (not an `InputEffect` at all). Scroll gestures
    /// never pass through here.
    public static func snapsToBottom(_ effects: [InputEffect]) -> Bool {
        effects.contains { effect in
            if case .send = effect { return true }
            return false
        }
    }
}
