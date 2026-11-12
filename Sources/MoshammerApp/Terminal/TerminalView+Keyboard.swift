#if canImport(UIKit)
import SessionKit
import TerminalCore
import UIKit

/// Hardware-keyboard keys and the paste action.
extension TerminalView {
    // MARK: Hardware keyboard

    /// Handles the presses we encode ourselves; returns the rest for the
    /// system (plain text, Return, Backspace, Option combinations that type
    /// characters take the system path to `insertText`).
    func handlePressesBegan(_ presses: Set<UIPress>) -> Set<UIPress> {
        var unhandled = Set<UIPress>()
        for press in presses {
            if let key = press.key, let keyEvent = Self.keyEvent(for: key) {
                perform(.key(keyEvent))
                startKeyRepeat(keyEvent)
            } else {
                unhandled.insert(press)
            }
        }
        return unhandled
    }

    /// Keys the soft-keyboard path cannot express: arrows, Escape, Tab,
    /// navigation and function keys (with any modifiers), and Control
    /// combinations. `nil` leaves the key to the system.
    static func keyEvent(for key: UIKey) -> KeyEvent? {
        let flags = key.modifierFlags
        if flags.contains(.command) { return nil }
        var modifiers: KeyModifiers = []
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.alternate) { modifiers.insert(.alt) }
        if flags.contains(.shift) { modifiers.insert(.shift) }

        let special: KeyEvent.Key? =
            switch key.keyCode {
            case .keyboardUpArrow: .arrowUp
            case .keyboardDownArrow: .arrowDown
            case .keyboardLeftArrow: .arrowLeft
            case .keyboardRightArrow: .arrowRight
            case .keyboardEscape: .escape
            case .keyboardTab: .tab
            case .keyboardPageUp: .pageUp
            case .keyboardPageDown: .pageDown
            case .keyboardHome: .home
            case .keyboardEnd: .end
            case .keyboardDeleteForward: .delete
            case .keyboardF1: .function(1)
            case .keyboardF2: .function(2)
            case .keyboardF3: .function(3)
            case .keyboardF4: .function(4)
            case .keyboardF5: .function(5)
            case .keyboardF6: .function(6)
            case .keyboardF7: .function(7)
            case .keyboardF8: .function(8)
            case .keyboardF9: .function(9)
            case .keyboardF10: .function(10)
            case .keyboardF11: .function(11)
            case .keyboardF12: .function(12)
            default: nil
            }
        if let special { return KeyEvent(special, modifiers: modifiers) }

        guard flags.contains(.control) else { return nil }
        // Control combinations: the character the key types without Control.
        let characters = key.charactersIgnoringModifiers
        guard characters.count == 1, let character = characters.lowercased().first else { return nil }
        modifiers.remove(.shift)
        return KeyEvent(.character(character), modifiers: modifiers)
    }

    func startKeyRepeat(_ event: KeyEvent) {
        stopKeyRepeat()
        let timer = Timer(fire: Date(timeIntervalSinceNow: 0.4), interval: 0.04, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.perform(.key(event)) }
        }
        RunLoop.main.add(timer, forMode: .common)
        repeatTimer = timer
    }

    func stopKeyRepeat() {
        repeatTimer?.invalidate()
        repeatTimer = nil
    }

    // MARK: Paste

    /// The paste action. The pasteboard is read only here, on the user's
    /// explicit request (iOS may show its own "Allow Paste" prompt), and the
    /// text is never logged.
    func pasteFromClipboard() {
        guard let controller = input else { return }
        let pasteboard = UIPasteboard.general
        // `hasStrings` does not read the content, so an empty clipboard causes no system prompt.
        let text = pasteboard.hasStrings ? AppLockController.withSystemPromptExpected { pasteboard.string } : nil
        switch PasteRequest.evaluate(text, with: controller) {
        case .empty:
            showToast("The clipboard has no text.")
        case .send(let effects):
            withInput { _ in effects }
        case .confirm(let confirmation):
            guard let text, let onPasteConfirmation else { return }
            onPasteConfirmation(confirmation) { [weak self] in
                self?.withInput { controller in
                    if case .send(let effects) = controller.paste(text, confirmed: true) { return effects }
                    return []
                }
            }
        }
    }
}
#endif
