#if canImport(UIKit)
import SwiftUI
import UIKit

/// Colours for error and warning *text* (PLAN M10). The system red and orange are made for
/// fills and icons: as small text on a light background they reach about 3.6:1 and 2.2:1,
/// below WCAG AA (4.5:1). These are darker in light mode (about 6:1 and 5.5:1 on white) and
/// the system colours in dark mode, where those pass.
extension UIColor {
    static let errorText = UIColor { traits in
        traits.userInterfaceStyle == .dark ? .systemRed : UIColor(red: 0.75, green: 0.11, blue: 0.09, alpha: 1)
    }

    static let warningText = UIColor { traits in
        traits.userInterfaceStyle == .dark ? .systemOrange : UIColor(red: 0.60, green: 0.35, blue: 0, alpha: 1)
    }

    /// The fill behind white text on the key bar and the terminal's overlays ("locked"
    /// modifier, "↓ n lines"): white on the system blue is 3.7:1; on this blue 5.4:1.
    static let accentFill = UIColor(red: 0, green: 0.40, blue: 0.85, alpha: 1)
}

extension Color {
    static let errorText = Color(uiColor: .errorText)
    static let warningText = Color(uiColor: .warningText)
}
#endif
