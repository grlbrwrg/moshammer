#if canImport(UIKit)
import MoshammerConfig
import SafariServices
import SessionKit
import TerminalCore
import UIKit

/// What the terminal asks the user: paste confirmation and everything about
/// links. The rules live in `SessionKit` (`PasteRequest`, `LinkOpenPolicy`,
/// tested on Linux); this file only shows their decisions.
extension TerminalViewController {
    // MARK: Paste

    func presentPasteConfirmation(_ confirmation: PasteConfirmation, confirm: @escaping () -> Void) {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(title: confirmation.title, message: confirmation.message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: confirmation.confirmLabel, style: .default) { _ in confirm() })
        present(alert, animated: true)
    }

    // MARK: Links

    func handleLink(_ request: LinkRequest) {
        guard presentedViewController == nil else { return }
        let mode = session.resolved.linkOpenMode
        if request.trigger == .longPress {
            presentLinkMenu(request, mode: mode)
            return
        }
        switch LinkOpenPolicy.decide(link: request.link, visibleText: request.visibleText, mode: mode) {
        case .open(let url, let target):
            open(url, target: target)
        case .copy(let url):
            copy(url)
        case .confirm(let url, let visibleText, let target):
            // The remote program chose both the text and the target (OSC 8).
            let shown = visibleText.trimmingCharacters(in: .whitespacesAndNewlines)
            let alert = UIAlertController(
                title: "Open this link?",
                message: (shown.isEmpty ? "" : "The text on screen reads:\n\(shown)\n\n") + "It opens:\n\(url)",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            alert.addAction(UIAlertAction(title: "Copy URL", style: .default) { [weak self] _ in self?.copy(url) })
            alert.addAction(UIAlertAction(title: "Open", style: .default) { [weak self] _ in
                self?.open(url, target: target)
            })
            present(alert, animated: true)
        case .refuse(let url, let reason):
            presentRefusal(url: url, reason: reason)
        }
    }

    /// Long press: the full URL with Open (when it may be opened) and Copy.
    private func presentLinkMenu(_ request: LinkRequest, mode: LinkOpenMode) {
        let url = request.link.url
        let sheet = UIAlertController(title: nil, message: url, preferredStyle: .actionSheet)
        if let target = LinkOpenPolicy.explicitOpenTarget(url: url, mode: mode) {
            sheet.addAction(UIAlertAction(title: "Open", style: .default) { [weak self] _ in
                self?.open(url, target: target)
            })
        }
        sheet.addAction(UIAlertAction(title: "Copy", style: .default) { [weak self] _ in self?.copy(url) })
        // The link's cells become a selection, with handles to change it (ADR 0016).
        sheet.addAction(UIAlertAction(title: "Select text", style: .default) { [weak self] _ in
            // After the sheet is gone: the edit menu is shown over the terminal.
            DispatchQueue.main.async { self?.terminalView.selectLink(request.link) }
        })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        // Anchor for popover-style presentation.
        sheet.popoverPresentationController?.sourceView = terminalView
        sheet.popoverPresentationController?.sourceRect = CGRect(origin: request.location, size: .zero)
            .insetBy(dx: -12, dy: -12)
        present(sheet, animated: true)
    }

    /// "Open link" in the selection's menu: the selected text is a URL the link policy
    /// allows (`SelectionRules.openableLink`); `open` checks the scheme once more.
    func openSelectedLink(_ link: SelectionRules.OpenableLink) {
        guard presentedViewController == nil else { return }
        open(link.url, target: link.target)
    }

    private func presentRefusal(url: String, reason: String) {
        let alert = UIAlertController(
            title: "Link not opened", message: "\(reason)\n\n\(url)", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Copy URL", style: .default) { [weak self] _ in self?.copy(url) })
        alert.addAction(UIAlertAction(title: "Close", style: .cancel))
        present(alert, animated: true)
    }

    private func copy(_ url: String) {
        UIPasteboard.general.string = url
        terminalView.showToast("Link copied")
    }

    /// Opens a URL the policy allowed. The scheme is checked once more here,
    /// right where it matters: nothing but http(s) reaches the in-app browser
    /// (which would raise an exception) and nothing but http(s)/mailto leaves
    /// the app.
    private func open(_ string: String, target: LinkOpenTarget) {
        guard case .allowed(let scheme) = LinkOpenPolicy.check(string), let url = URL(string: string) else {
            presentRefusal(url: string, reason: "The link is not a valid URL.")
            return
        }
        if target == .inApp, LinkOpenPolicy.browserSchemes.contains(scheme),
           LinkOpenPolicy.browserSchemes.contains(url.scheme?.lowercased() ?? "") {
            restoreKeyboardAfterBrowser = terminalView.isFirstResponder
            let browser = SFSafariViewController(url: url)
            browser.dismissButtonStyle = .close
            browser.delegate = self
            present(browser, animated: true)
        } else {
            UIApplication.shared.open(url, options: [:]) { [weak self] opened in
                Task { @MainActor in
                    if !opened { self?.terminalView.showToast("No app could open the link.") }
                }
            }
        }
    }
}

// SafariServices does not mark the delegate as main-actor; it is called on the main thread.
extension TerminalViewController: @preconcurrency SFSafariViewControllerDelegate {
    func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
        if restoreKeyboardAfterBrowser { terminalView.becomeFirstResponder() }
        restoreKeyboardAfterBrowser = false
    }
}
#endif
