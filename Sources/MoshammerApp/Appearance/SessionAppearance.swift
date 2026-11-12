#if canImport(UIKit)
import MoshammerConfig
import SessionKit
import SwiftUI
import TerminalCore

/// Applying a saved theme to running sessions (ADR 0013). Everything else of a live session
/// (key bar, gestures, scrolling) stays as it was opened; the theme is the exception because
/// the theme editor can be opened from the terminal, where the result should be visible.
extension SessionModel {
    /// The session's theme, when the config still has it.
    func currentTheme(in configuration: Configuration) -> Theme? {
        configuration.theme(id: resolved.theme.id)
    }

    /// The text size differs from the theme's (after a pinch or the options menu).
    var hasOwnFontSize: Bool {
        Double(fontSize) != FontSizing.sessionSize(for: resolved.theme)
    }

    /// Takes over a new version of the session's theme: colours for the running engine and
    /// for the next connection, font family and size.
    func applyTheme(_ theme: Theme) {
        objectWillChange.send()
        resolved.theme = theme
        themeColors = TerminalThemeColors(theme: theme)
        font = TerminalFontChoice(family: theme.fontFamily)
        fontSize = CGFloat(FontSizing.sessionSize(for: theme))
        if let engine = live?.engine {
            engine.setDefaultColors(
                foreground: themeColors?.foreground ?? TerminalTheme.foreground, background: backgroundColor,
                cursor: themeColors?.cursor)
            try? engine.setPalette(themeColors?.palette256)
        }
    }
}

extension SessionManager {
    /// A theme was saved: every live session that uses it shows the new version.
    func themeSaved(_ theme: Theme) {
        for session in sessions where session.resolved.theme.id == theme.id {
            session.applyTheme(theme)
        }
        terminal?.appearanceChanged()
    }
}

extension AppModel {
    /// Saves a theme (new version of an existing one) and applies it to the live sessions.
    func saveTheme(_ theme: Theme, completion: ((Bool) -> Void)? = nil) {
        var new = configuration
        guard let index = new.themes.firstIndex(where: { $0.id == theme.id }) else {
            completion?(false)
            return
        }
        new.themes[index] = theme
        apply(new) { [weak self] saved in
            if saved { self?.sessions.themeSaved(theme) }
            completion?(saved)
        }
    }
}
#endif
