import Foundation
import MoshammerConfig
import TerminalCore

/// How a link is opened.
public enum LinkOpenTarget: Hashable, Sendable {
    /// `SFSafariViewController` inside the app (http and https only).
    case inApp
    /// Handed to the system: the default browser, or Mail for `mailto:`.
    case system
}

/// What tapping a link does.
public enum LinkOpenDecision: Hashable, Sendable {
    case open(url: String, target: LinkOpenTarget)
    /// `link_open_mode = "copy"`: put the URL on the pasteboard.
    case copy(url: String)
    /// An OSC 8 link whose visible text is not its target: show the full URL and ask first.
    case confirm(url: String, visibleText: String, target: LinkOpenTarget)
    /// Never opened. The UI shows the URL and offers to copy it.
    case refuse(url: String, reason: String)
}

/// The rules for opening links found in terminal output. Terminal output is untrusted: a
/// remote program (or a file you `cat`) chooses both the text and, with OSC 8, the target.
///
/// - **Schemes:** only `http` and `https` are opened (in the app's Safari view or the system
///   browser, per `app.link_open_mode`), and `mailto` (always by the system). Everything else —
///   `javascript:`, `data:`, `file:`, `ftp:`, `ssh:`, `tel:`, app schemes — is refused; the
///   user can still copy the URL.
/// - **Shape:** the URL must parse, http(s) needs a host, and control characters, spaces or
///   invisible format characters (bidi overrides) anywhere refuse it.
/// - **OSC 8 mismatch:** a hyperlink set by the remote program is opened directly only when
///   the text on screen *is* its target. Otherwise the decision is `.confirm`, so the user sees
///   the real URL first. Links detected in the text are what the user sees, so they open
///   directly.
/// - **Copy mode** copies without asking; refused schemes can be copied too.
public enum LinkOpenPolicy {
    public static let browserSchemes: Set<String> = ["http", "https"]
    public static let systemSchemes: Set<String> = ["mailto"]

    public static func decide(link: TerminalLink, visibleText: String, mode: LinkOpenMode) -> LinkOpenDecision {
        let url = link.url
        switch check(url) {
        case .refused(let reason):
            return .refuse(url: url, reason: reason)
        case .allowed(let scheme):
            if mode == .copy { return .copy(url: url) }
            let target: LinkOpenTarget = (mode == .inApp && browserSchemes.contains(scheme)) ? .inApp : .system
            if link.source == .hyperlink, !textShowsTarget(visibleText, url: url) {
                return .confirm(url: url, visibleText: visibleText, target: target)
            }
            return .open(url: url, target: target)
        }
    }

    /// The target for an explicit "Open" on a link whose full URL the user has just been shown
    /// (the long-press menu). `nil` when the URL must not be opened.
    public static func explicitOpenTarget(url: String, mode: LinkOpenMode) -> LinkOpenTarget? {
        guard case .allowed(let scheme) = check(url) else { return nil }
        return (mode != .system && browserSchemes.contains(scheme)) ? .inApp : .system
    }

    public enum Check: Hashable, Sendable {
        /// The lowercased scheme.
        case allowed(scheme: String)
        case refused(reason: String)
    }

    /// Scheme allowlist and shape check.
    public static func check(_ url: String) -> Check {
        guard !url.isEmpty else { return .refused(reason: "The link is empty.") }
        // Control characters and whitespace have no place in a URL. Checking scalars also
        // catches a leading space or tab that some parsers would skip before the scheme.
        // Format characters (bidi overrides, zero-width joiners) can make the URL read as another.
        let bad = url.unicodeScalars.contains { scalar in
            scalar.value < 0x21 || scalar.value == 0x7F || (0x80...0x9F).contains(scalar.value)
                || scalar.properties.isWhitespace || scalar.properties.generalCategory == .format
        }
        guard !bad else { return .refused(reason: "The link contains spaces or invisible characters.") }

        guard let colon = url.firstIndex(of: ":") else { return .refused(reason: "The link has no scheme.") }
        let scheme = url[..<colon].lowercased()
        let schemeIsWellFormed = scheme.first.map { $0.isASCII && $0.isLetter } == true
            && scheme.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) }
        guard schemeIsWellFormed else { return .refused(reason: "The link has no valid scheme.") }

        guard browserSchemes.contains(scheme) || systemSchemes.contains(scheme) else {
            return .refused(reason: "Links of type \"\(scheme):\" are not opened.")
        }
        guard let components = URLComponents(string: url), components.scheme?.lowercased() == scheme else {
            return .refused(reason: "The link is not a valid URL.")
        }
        if browserSchemes.contains(scheme) {
            guard let host = components.host, !host.isEmpty else {
                return .refused(reason: "The link has no host name.")
            }
        } else {
            // mailto:someone@example.com
            guard components.path.contains("@") else { return .refused(reason: "The link has no mail address.") }
        }
        return .allowed(scheme: scheme)
    }

    /// Whether the text on screen is the target itself. Tolerates surrounding whitespace and a
    /// trailing slash; nothing else (not case, not a missing scheme: `example.com` linking to
    /// `https://example.com.evil.test` must not pass).
    public static func textShowsTarget(_ text: String, url: String) -> Bool {
        func normalised(_ s: String) -> Substring {
            var result = Substring(s.trimmingCharacters(in: .whitespacesAndNewlines))
            if result.hasSuffix("/") { result = result.dropLast() }
            return result
        }
        let shown = normalised(text)
        return !shown.isEmpty && shown == normalised(url)
    }

    /// The text a link shows on screen: the characters of its segments, rows joined without a
    /// separator (a wrapped link continues on the next row).
    public static func visibleText(of link: TerminalLink, in rows: [TerminalTextRow]) -> String {
        var result = ""
        for segment in link.segments {
            guard let row = rows.first(where: { $0.row == segment.row }) else { continue }
            for (index, character) in row.text.enumerated() where index < row.columns.count {
                if segment.columns.contains(row.columns[index]) { result.append(character) }
            }
        }
        return result
    }
}
