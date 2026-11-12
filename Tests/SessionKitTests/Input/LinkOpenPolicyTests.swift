import MoshammerConfig
import TerminalCore
import Testing

@testable import SessionKit

@Suite struct LinkOpenPolicyTests {
    private func detected(_ url: String) -> TerminalLink {
        TerminalLink(url: url, segments: [LinkSegment(row: 0, columns: 0..<url.count)], source: .detected)
    }

    private func hyperlink(_ url: String) -> TerminalLink {
        TerminalLink(url: url, segments: [LinkSegment(row: 0, columns: 0..<4)], source: .hyperlink)
    }

    private func decide(_ link: TerminalLink, text: String? = nil, mode: LinkOpenMode = .inApp) -> LinkOpenDecision {
        LinkOpenPolicy.decide(link: link, visibleText: text ?? link.url, mode: mode)
    }

    @Test func detectedWebLinksOpenDirectlyPerMode() {
        let url = "https://example.com/a?b=c#d"
        #expect(decide(detected(url)) == .open(url: url, target: .inApp))
        #expect(decide(detected(url), mode: .system) == .open(url: url, target: .system))
        #expect(decide(detected(url), mode: .copy) == .copy(url: url))
        #expect(decide(detected("http://10.0.0.5:8080/x")) == .open(url: "http://10.0.0.5:8080/x", target: .inApp))
        #expect(decide(detected("HTTPS://Example.com")) == .open(url: "HTTPS://Example.com", target: .inApp))
        #expect(decide(detected("http://[::1]:3000/")) == .open(url: "http://[::1]:3000/", target: .inApp))
    }

    @Test func mailtoAlwaysGoesToTheSystem() {
        let url = "mailto:alice@example.com"
        #expect(decide(detected(url)) == .open(url: url, target: .system))
        #expect(decide(detected(url), mode: .system) == .open(url: url, target: .system))
        #expect(decide(detected(url), mode: .copy) == .copy(url: url))
        guard case .refuse = decide(detected("mailto:nobody")) else {
            Issue.record("mailto without an address must be refused")
            return
        }
    }

    @Test(arguments: [
        "javascript:alert(1)", "JavaScript:alert(1)", "data:text/html,<script>alert(1)</script>",
        "file:///etc/passwd", "ftp://example.com/x", "ssh://host", "tel:+491234", "sms:+491234",
        "x-apple-reminder://", "moshammer://x", "shortcuts://run-shortcut?name=x", "itms-services://?action=x",
        "blob:https://example.com/1", "vbscript:x", "about:blank",
    ])
    func otherSchemesAreNeverOpened(url: String) {
        for mode in [LinkOpenMode.inApp, .system, .copy] {
            for link in [detected(url), hyperlink(url)] {
                guard case .refuse(let refused, let reason) = decide(link, mode: mode) else {
                    Issue.record("\(url) must be refused in \(mode)")
                    continue
                }
                #expect(refused == url)
                #expect(!reason.isEmpty)
            }
        }
        #expect(LinkOpenPolicy.explicitOpenTarget(url: url, mode: .inApp) == nil)
    }

    @Test(arguments: [
        "", "example.com", "//example.com", "https://", "https:///path", "http:", " https://example.com",
        "\thttps://example.com", "https://exa mple.com", "https://example.com/\u{1b}[0m", "java\nscript:alert(1)",
        "https://example.com\u{00a0}", ":https://example.com", "1http://example.com",
        "https://example.com/\u{202e}gpj.exe", "https://exam\u{200b}ple.com",
    ])
    func malformedLinksAreRefused(url: String) {
        guard case .refuse = decide(detected(url)) else {
            Issue.record("\(url.debugDescription) must be refused")
            return
        }
    }

    @Test func hyperlinkWhoseTextIsItsTargetOpensDirectly() {
        let url = "https://example.com/docs"
        #expect(decide(hyperlink(url), text: url) == .open(url: url, target: .inApp))
        #expect(decide(hyperlink(url), text: "  \(url)/ ") == .open(url: url, target: .inApp))
        #expect(decide(hyperlink(url + "/"), text: url, mode: .system) == .open(url: url + "/", target: .system))
    }

    @Test func hyperlinkWithOtherTextNeedsConfirmation() {
        let url = "https://evil.example/login"
        #expect(decide(hyperlink(url), text: "https://bank.example/login")
            == .confirm(url: url, visibleText: "https://bank.example/login", target: .inApp))
        #expect(decide(hyperlink(url), text: "click here", mode: .system)
            == .confirm(url: url, visibleText: "click here", target: .system))
        // Not even a missing scheme, another case or a prefix passes.
        #expect(decide(hyperlink("https://example.com"), text: "example.com")
            == .confirm(url: "https://example.com", visibleText: "example.com", target: .inApp))
        #expect(decide(hyperlink("https://example.com.evil.test"), text: "https://example.com")
            == .confirm(url: "https://example.com.evil.test", visibleText: "https://example.com", target: .inApp))
        #expect(decide(hyperlink("https://example.com/A"), text: "https://example.com/a")
            == .confirm(url: "https://example.com/A", visibleText: "https://example.com/a", target: .inApp))
        #expect(decide(hyperlink(url), text: "") == .confirm(url: url, visibleText: "", target: .inApp))
        // mailto: confirmed too, opened by the system.
        #expect(decide(hyperlink("mailto:a@b.example"), text: "mail me")
            == .confirm(url: "mailto:a@b.example", visibleText: "mail me", target: .system))
    }

    @Test func copyModeNeverAsksAndRefusalWinsOverMismatch() {
        #expect(decide(hyperlink("https://evil.example"), text: "nice", mode: .copy) == .copy(url: "https://evil.example"))
        guard case .refuse = decide(hyperlink("javascript:alert(1)"), text: "https://example.com") else {
            Issue.record("a javascript: hyperlink must be refused, not confirmed")
            return
        }
    }

    @Test func detectedLinksNeverNeedConfirmation() {
        // The text is the URL by construction; a differing `visibleText` argument changes nothing.
        #expect(decide(detected("https://example.com"), text: "something else")
            == .open(url: "https://example.com", target: .inApp))
    }

    @Test func explicitOpenFromTheLongPressMenu() {
        #expect(LinkOpenPolicy.explicitOpenTarget(url: "https://example.com", mode: .inApp) == .inApp)
        #expect(LinkOpenPolicy.explicitOpenTarget(url: "https://example.com", mode: .system) == .system)
        // In copy mode a tap copies; the menu's Open still opens, in the app.
        #expect(LinkOpenPolicy.explicitOpenTarget(url: "https://example.com", mode: .copy) == .inApp)
        #expect(LinkOpenPolicy.explicitOpenTarget(url: "mailto:a@b.example", mode: .inApp) == .system)
        #expect(LinkOpenPolicy.explicitOpenTarget(url: "file:///etc/passwd", mode: .system) == nil)
    }

    @Test func visibleTextOfSegments() {
        let rows = [
            TerminalTextRow(row: 0, text: "see https://exam", columns: Array(0..<16), wrapsToNextRow: true),
            TerminalTextRow(row: 1, text: "ple.com/x now", columns: Array(0..<13), wrapsToNextRow: false),
            TerminalTextRow(row: 2, text: "日本 ab", columns: [0, 2, 4, 5, 6], wrapsToNextRow: false),
        ]
        let wrapped = TerminalLink(
            url: "https://example.com/x",
            segments: [LinkSegment(row: 0, columns: 4..<16), LinkSegment(row: 1, columns: 0..<9)], source: .detected)
        #expect(LinkOpenPolicy.visibleText(of: wrapped, in: rows) == "https://example.com/x")

        let wide = TerminalLink(url: "https://x.example", segments: [LinkSegment(row: 2, columns: 0..<4)], source: .hyperlink)
        #expect(LinkOpenPolicy.visibleText(of: wide, in: rows) == "日本")
        let missingRow = TerminalLink(url: "u", segments: [LinkSegment(row: 9, columns: 0..<4)], source: .hyperlink)
        #expect(LinkOpenPolicy.visibleText(of: missingRow, in: rows) == "")
    }

    @Test func endToEndWithTheEngine() throws {
        let engine = try GhosttyTerminalEngine(cols: 40, rows: 5)
        engine.feed("go https://example.com/a now\r\n")
        engine.feed("\u{1b}]8;;https://evil.example/\u{1b}\\https://good.example\u{1b}]8;;\u{1b}\\\r\n")
        engine.feed("\u{1b}]8;;javascript:alert(1)\u{1b}\\tap me\u{1b}]8;;\u{1b}\\\r\n")
        let rows = engine.text(inViewportRows: 0..<5)
        let detector = LinkDetector(gridColumns: 40)

        let plain = try #require(detector.link(atColumn: 5, row: 0, in: engine))
        #expect(LinkOpenPolicy.decide(link: plain, visibleText: LinkOpenPolicy.visibleText(of: plain, in: rows), mode: .inApp)
            == .open(url: "https://example.com/a", target: .inApp))
        #expect(detector.link(atColumn: 1, row: 0, in: engine) == nil)

        let phish = try #require(detector.link(atColumn: 3, row: 1, in: engine))
        #expect(phish.source == .hyperlink)
        #expect(LinkOpenPolicy.decide(link: phish, visibleText: LinkOpenPolicy.visibleText(of: phish, in: rows), mode: .inApp)
            == .confirm(url: "https://evil.example/", visibleText: "https://good.example", target: .inApp))

        let script = try #require(detector.link(atColumn: 2, row: 2, in: engine))
        guard case .refuse = LinkOpenPolicy.decide(
            link: script, visibleText: LinkOpenPolicy.visibleText(of: script, in: rows), mode: .system)
        else {
            Issue.record("javascript: OSC 8 link must be refused")
            return
        }
    }
}
