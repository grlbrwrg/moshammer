#if canImport(UIKit)
import SessionKit
import TerminalCore
import UIKit

/// A link the user tapped or long-pressed, for the view controller to act on.
struct LinkRequest {
    enum Trigger {
        case tap
        case longPress
    }

    var link: TerminalLink
    /// What the link shows on screen (for the OSC 8 mismatch check).
    var visibleText: String
    var trigger: Trigger
    /// Where the finger was, in the terminal view (anchor for the menu).
    var location: CGPoint
}

extension TerminalView {
    /// The link under a point: an OSC 8 hyperlink first, then URLs detected
    /// in the viewport text (`LinkDetector`).
    ///
    /// A finger is less precise than a text row is tall, so a tap in the
    /// upper or lower part of a row also tries the row above or below.
    func linkRequest(at point: GesturePoint, trigger: LinkRequest.Trigger) -> LinkRequest? {
        guard let engine = pump?.engine else { return nil }
        let size = engine.size
        guard size.rows > 0, size.cols > 0 else { return nil }
        let rows = engine.text(inViewportRows: 0..<size.rows)
        let detector = LinkDetector(gridColumns: size.cols)
        let cellHeight = Double(renderer.metrics.cellHeight)

        var tried: [Int] = []
        for offset in [0, -0.4, 0.4] {
            let (column, row) = cell(at: GesturePoint(x: point.x, y: point.y + offset * cellHeight))
            guard !tried.contains(row) else { continue }
            tried.append(row)
            let link = detector.link(atColumn: column, row: row, in: rows) { column, row in
                engine.hyperlinkURI(atViewportColumn: column, row: row)
            }
            if let link {
                return LinkRequest(
                    link: link, visibleText: LinkOpenPolicy.visibleText(of: link, in: rows), trigger: trigger,
                    location: CGPoint(x: point.x, y: point.y))
            }
        }
        return nil
    }
}
#endif
