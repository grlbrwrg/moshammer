import TerminalCore

/// The text of the "paste this?" alert. It describes the clipboard text by size only, never
/// by content.
public struct PasteConfirmation: Hashable, Sendable {
    public var title: String
    public var message: String
    public var confirmLabel: String

    public init(concerns: PasteConcerns, lineCount: Int, characterCount: Int) {
        let lines = lineCount == 1 ? "1 line" : "\(lineCount) lines"
        let characters = characterCount == 1 ? "1 character" : "\(characterCount) characters"
        title = concerns.contains(.multiline) ? "Paste \(lines)?" : "Paste this text?"
        var parts = ["The clipboard holds \(lines) (\(characters))."]
        if concerns.contains(.multiline) {
            parts.append("In a shell, every line break runs the line before it.")
        }
        if concerns.contains(.unsafe), !concerns.contains(.multiline) {
            parts.append("The text contains characters that can run a command without Enter.")
        } else if concerns.contains(.unsafe) {
            parts.append("It also contains characters that can end a bracketed paste early.")
        }
        message = parts.joined(separator: " ")
        confirmLabel = "Paste"
    }
}

/// What the paste button does with what the pasteboard returned.
public enum PasteRequest: Hashable, Sendable {
    /// Nothing to paste; tell the user.
    case empty
    /// Send these effects.
    case send([InputEffect])
    /// Ask first, then call `InputController.paste(_:confirmed: true)`.
    case confirm(PasteConfirmation)

    /// Runs the pasteboard text through the controller's paste rules.
    public static func evaluate(_ text: String?, with controller: InputController) -> PasteRequest {
        guard let text, !text.isEmpty else { return .empty }
        switch controller.paste(text) {
        case .send(let effects):
            return effects.isEmpty ? .empty : .send(effects)
        case .needsConfirmation(let concerns, let lineCount):
            return .confirm(PasteConfirmation(concerns: concerns, lineCount: lineCount, characterCount: text.count))
        }
    }
}
