import TerminalCore

/// What the terminal view tells VoiceOver (PLAN M10): one element with a name and, as its
/// value, the last few lines of text around the cursor. This is not screen-reader terminal
/// support (no review cursor, no announcements of new output); it gives a VoiceOver user
/// the prompt and the latest output when the terminal is focused.
///
/// The value is terminal content. It is built only when an assistive technology asks for
/// it, handed to the accessibility API, and never stored or logged.
public enum TerminalAccessibility {
    /// Lines spoken at most.
    public static let defaultLineLimit = 4
    /// Characters spoken at most (a screen-wide line of box drawing says nothing).
    public static let characterLimit = 600

    public static func label(sessionName: String) -> String {
        sessionName.isEmpty ? "Terminal" : "Terminal, \(sessionName)"
    }

    /// The cursor's row and the rows with text right above it, oldest first; when there is
    /// no text at or above the cursor, the last rows with text anywhere on the screen.
    ///
    /// - Parameters:
    ///   - rows: the viewport's rows (`TerminalEngine.text(inViewportRows:)`), in order.
    ///   - cursorRow: the cursor's viewport row; `nil` when it is not on screen.
    public static func value(
        rows: [TerminalTextRow], cursorRow: Int?, lineLimit: Int = defaultLineLimit
    ) -> String {
        let limit = max(1, lineLimit)
        let lines = rows.map { (row: $0.row, text: spoken($0.text)) }.filter { !$0.text.isEmpty }
        guard !lines.isEmpty else { return "Empty screen" }
        var chosen = lines
        if let cursorRow {
            let upToCursor = lines.filter { $0.row <= cursorRow }
            if !upToCursor.isEmpty { chosen = upToCursor }
        }
        var text = chosen.suffix(limit).map(\.text).joined(separator: "\n")
        if text.count > characterLimit { text = String(text.suffix(characterLimit)) }
        return text
    }

    /// A row as it is worth speaking: without the padding, and empty when it holds nothing
    /// but frame characters (box drawing, block elements, Powerline separators).
    static func spoken(_ text: String) -> String {
        let trimmed = text.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        let hasContent = trimmed.unicodeScalars.contains { scalar in
            if scalar == " " { return false }
            if (0x2500...0x259F).contains(scalar.value) { return false }
            if (0xE0B0...0xE0B3).contains(scalar.value) { return false }
            return true
        }
        return hasContent ? trimmed : ""
    }
}
