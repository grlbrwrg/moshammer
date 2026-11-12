#if canImport(UIKit)
import SessionKit
import UIKit

/// Theme and text size while a session is on screen (ADR 0013).
extension TerminalViewController {
    /// The session's theme was saved in the theme editor: new colours behind the grid and a
    /// full redraw. (The engine already has the colours; font and size arrive through
    /// `apply`, like every other session option.)
    func appearanceChanged() {
        guard isViewLoaded else { return }
        let background = UIColor(session.backgroundColor)
        view.backgroundColor = background
        terminalView.backgroundColor = background
        applySelectionAppearance()
        terminalView.renderer.invalidate()
        terminalView.wake()
    }

    /// The selection highlight of the session's theme (its `selection` colour, or a blue
    /// that suits its background), and how the selection's "Open link" opens.
    func applySelectionAppearance() {
        terminalView.selectionTint =
            session.themeColors?.selectionTint
            ?? SelectionTint(themeSelection: nil, background: session.backgroundColor)
        terminalView.selectionLinkOpenMode = session.resolved.linkOpenMode
    }

    /// A pinch on the terminal changed the text size. The size belongs to the session (it is
    /// kept across session switches); the theme changes only through "Save size to theme" in
    /// the options menu.
    func pinchChangedFontSize(_ size: CGFloat, ended: Bool) {
        if session.fontSize != size { session.fontSize = size }
        if ended {
            terminalView.showToast("Text size \(FontSizing.label(Double(size)))\n⋯ › Save size to theme keeps it")
        }
    }
}
#endif
