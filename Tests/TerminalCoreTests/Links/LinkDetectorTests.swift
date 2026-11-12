import TerminalCore
import Testing

/// A text row with one column per character unless columns are given.
private func row(_ index: Int, _ text: String, wraps: Bool = false, columns: [Int]? = nil) -> TerminalTextRow {
    TerminalTextRow(row: index, text: text, columns: columns ?? Array(0..<text.count), wrapsToNextRow: wraps)
}

private func urls(_ rows: [TerminalTextRow], gridColumns: Int? = nil) -> [String] {
    LinkDetector(gridColumns: gridColumns).links(in: rows).map(\.url)
}

private func urls(_ line: String) -> [String] { urls([row(0, line)]) }

@Suite struct LinkDetectorTests {
    @Test func simpleURLAndSegment() {
        let links = LinkDetector().links(in: [row(0, "see https://example.com/path.")])
        #expect(links == [TerminalLink(
            url: "https://example.com/path", segments: [LinkSegment(row: 0, columns: 4..<28)], source: .detected)])
    }

    @Test func schemes() {
        #expect(urls("http://a.io ftp://files.example.org/x file:///etc/hosts ssh://me@host:2222")
            == ["http://a.io", "ftp://files.example.org/x", "file:///etc/hosts", "ssh://me@host:2222"])
        #expect(urls("write to mailto:me@example.com.") == ["mailto:me@example.com"])
        #expect(urls("HTTPS://EXAMPLE.COM/A") == ["HTTPS://EXAMPLE.COM/A"])
        #expect(urls("visit www.example.com/docs.") == ["https://www.example.com/docs"])
        #expect(urls("IPv6 http://[::1]:8080/x ok") == ["http://[::1]:8080/x"])
        #expect(urls("query https://a.com/s?q=1&r=a+b#frag") == ["https://a.com/s?q=1&r=a+b#frag"])
    }

    @Test func noFalsePositives() {
        #expect(urls("foo.bar") == [])
        #expect(urls("open file.txt and a.b.c, then www.") == [])
        #expect(urls("www.localhost") == [])
        #expect(urls("xhttp://a.com notawww.example.com") == [])
        #expect(urls("http:// nothing") == [])
        #expect(urls("mailto: nobody") == [])
        #expect(urls("") == [])
    }

    @Test func trailingPunctuation() {
        #expect(urls("(see https://x.org/a), and") == ["https://x.org/a"])
        #expect(urls("done: https://a.com/x?, then") == ["https://a.com/x"])
        #expect(urls("wow https://a.com/x...!") == ["https://a.com/x"])
        #expect(urls("https://a.com/x;") == ["https://a.com/x"])
    }

    @Test func bracketsAndQuotes() {
        #expect(urls("(https://x.org/a)") == ["https://x.org/a"])
        #expect(urls("https://en.wikipedia.org/wiki/Foo_(bar)") == ["https://en.wikipedia.org/wiki/Foo_(bar)"])
        #expect(urls("(https://en.wikipedia.org/wiki/Foo_(bar))") == ["https://en.wikipedia.org/wiki/Foo_(bar)"])
        #expect(urls("[docs](https://docs.example.com/x)") == ["https://docs.example.com/x"])
        #expect(urls("[https://a.com](https://b.com/p)") == ["https://a.com", "https://b.com/p"])
        #expect(urls("'https://a.com/x'") == ["https://a.com/x"])
        #expect(urls("\"https://a.com/x\" and `https://b.com`") == ["https://a.com/x", "https://b.com"])
        #expect(urls("<https://a.com/x>") == ["https://a.com/x"])
        #expect(urls("https://a.com/it's") == ["https://a.com/it's"])
    }

    @Test func boxDrawingBordersEndTheURL() {
        #expect(urls("│https://a.com/x│") == ["https://a.com/x"])
    }

    @Test func wrappedURLJoinsRows() {
        let rows = [row(0, "go https://exa", wraps: true), row(1, "mple.com/a b"), row(2, "https://c.com")]
        let links = LinkDetector().links(in: rows)
        #expect(links.map(\.url) == ["https://example.com/a", "https://c.com"])
        #expect(links[0].segments == [LinkSegment(row: 0, columns: 3..<14), LinkSegment(row: 1, columns: 0..<10)])
        #expect(links[1].segments == [LinkSegment(row: 2, columns: 0..<13)])
    }

    @Test func rowsWithoutWrapAreNotJoined() {
        // Without a known grid width the row's right edge is unknown.
        #expect(urls([row(0, "https://exa"), row(1, "mple.com")]) == ["https://exa"])
        // A wrap flag only joins the directly following row.
        #expect(urls([row(0, "https://exa", wraps: true), row(2, "mple.com")]) == ["https://exa"])
    }

    @Test func blankCellsAtTheEndOfAWrappedRowSeparate() {
        let rows = [row(0, "see http://a.com", wraps: true), row(1, "next")]
        #expect(urls(rows, gridColumns: 20) == ["http://a.com"])
        #expect(urls(rows, gridColumns: 16) == ["http://a.comnext"], "a full row really continues")
    }

    @Test func wideCharactersBeforeTheURL() {
        // 日本 occupy columns 0-1 and 2-3; the space is column 4.
        let text = "日本 https://a.com"
        let columns = [0, 2, 4] + Array(5..<(5 + 13))
        let links = LinkDetector().links(in: [row(0, text, columns: columns)])
        #expect(links.map(\.url) == ["https://a.com"])
        #expect(links.first?.segments == [LinkSegment(row: 0, columns: 5..<18)])
    }

    @Test func hitTesting() {
        let columns = [0, 2, 4] + Array(5..<(5 + 13))
        let rows = [row(0, "日本 https://a.com", columns: columns), row(1, "x https://b.com/", wraps: true), row(2, "more y")]
        let detector = LinkDetector()
        #expect(detector.link(atColumn: 5, row: 0, in: rows)?.url == "https://a.com")
        #expect(detector.link(atColumn: 17, row: 0, in: rows)?.url == "https://a.com")
        #expect(detector.link(atColumn: 18, row: 0, in: rows) == nil)
        #expect(detector.link(atColumn: 1, row: 0, in: rows) == nil, "right half of a wide character before the URL")
        #expect(detector.link(atColumn: 2, row: 2, in: rows)?.url == "https://b.com/more", "tap on the wrapped part")
        #expect(detector.link(atColumn: 5, row: 2, in: rows) == nil)
    }

    @Test func osc8TakesPrecedence() {
        let rows = [row(0, "docs https://plain.com")]
        // OSC 8 covers "docs" (0-3) and, overlapping, the plain URL's first cells (5-9).
        let uri: (Int, Int) -> String? = { column, row in
            guard row == 0 else { return nil }
            if (0..<4).contains(column) { return "https://osc8.example/docs" }
            if (5..<10).contains(column) { return "https://other.example" }
            return nil
        }
        let detector = LinkDetector()
        #expect(detector.link(atColumn: 2, row: 0, in: rows, hyperlinkURI: uri)
            == TerminalLink(url: "https://osc8.example/docs", segments: [LinkSegment(row: 0, columns: 0..<4)], source: .hyperlink))
        #expect(detector.link(atColumn: 6, row: 0, in: rows, hyperlinkURI: uri)?.url == "https://other.example")
        #expect(detector.link(atColumn: 12, row: 0, in: rows, hyperlinkURI: uri)
            == TerminalLink(url: "https://plain.com", segments: [LinkSegment(row: 0, columns: 5..<22)], source: .detected))
        #expect(detector.link(atColumn: 4, row: 0, in: rows, hyperlinkURI: uri) == nil)
    }

    @Test func withTheRealEngine() throws {
        let (engine, _) = try makeEngine(cols: 20, rows: 5)
        engine.feed("\(esc)]8;;https://osc8.example/\(esc)\\click\(esc)]8;;\(esc)\\ here\r\n")
        engine.feed("see https://example.com/a/long/path ok")
        let detector = LinkDetector(gridColumns: 20)

        let hyperlink = try #require(detector.link(atColumn: 2, row: 0, in: engine))
        #expect(hyperlink == TerminalLink(
            url: "https://osc8.example/", segments: [LinkSegment(row: 0, columns: 0..<5)], source: .hyperlink))
        #expect(detector.link(atColumn: 7, row: 0, in: engine) == nil)

        // "see https://example." | "com/a/long/path ok"
        let wrapped = try #require(detector.link(atColumn: 3, row: 2, in: engine))
        #expect(wrapped.url == "https://example.com/a/long/path")
        #expect(wrapped.segments == [LinkSegment(row: 1, columns: 4..<20), LinkSegment(row: 2, columns: 0..<15)])
    }

    @Test func wideCharactersWithTheRealEngine() throws {
        let (engine, _) = try makeEngine(cols: 30, rows: 2)
        engine.feed("日本語 https://a.jp/x")
        let links = LinkDetector(gridColumns: 30).links(in: engine.text(inViewportRows: 0..<2))
        #expect(links.map(\.url) == ["https://a.jp/x"])
        #expect(links.first?.segments == [LinkSegment(row: 0, columns: 7..<21)])
    }

    // MARK: Unflagged wraps (Mosh, Zellij)

    @Test func unflaggedFullWidthWrapJoinsTwoRows() {
        // 16 columns: "see https://exam" | "ple.com/a ok"
        let rows = [row(0, "see https://exam"), row(1, "ple.com/a ok")]
        let links = LinkDetector(gridColumns: 16).links(in: rows)
        #expect(links == [TerminalLink(
            url: "https://example.com/a",
            segments: [LinkSegment(row: 0, columns: 4..<16), LinkSegment(row: 1, columns: 0..<9)], source: .detected)])
    }

    @Test func unflaggedFullWidthWrapJoinsThreeRows() {
        let rows = [row(0, "go https://a.com"), row(1, "/very/long/path/"), row(2, "end?x=1 done"), row(3, "next line")]
        let links = LinkDetector(gridColumns: 16).links(in: rows)
        #expect(links.map(\.url) == ["https://a.com/very/long/path/end?x=1"])
        #expect(links.first?.segments == [
            LinkSegment(row: 0, columns: 3..<16), LinkSegment(row: 1, columns: 0..<16), LinkSegment(row: 2, columns: 0..<7),
        ])
    }

    @Test func unflaggedWrapInsideZellijPanes() {
        // Two panes side by side: left content in columns 1-12, right in 15-25.
        let rows = [
            row(0, "│https://exam││ls -l      │"),
            row(1, "│ple.com/a/b ││see http://│"),
            row(2, "│more text   ││x.y/z      │"),
        ]
        let links = LinkDetector(gridColumns: 27).links(in: rows)
        #expect(links.map(\.url) == ["https://example.com/a/b", "http://x.y/z"])
        #expect(links.first?.segments == [LinkSegment(row: 0, columns: 1..<13), LinkSegment(row: 1, columns: 1..<12)])
        #expect(links.last?.segments == [LinkSegment(row: 1, columns: 19..<26), LinkSegment(row: 2, columns: 15..<20)])
    }

    @Test func zellijContinuationNeedsTheLeftBorderInTheSameColumn() {
        let rows = [row(0, "│https://exam│"), row(1, "ple.com      │")]
        #expect(urls(rows, gridColumns: 14) == ["https://exam"])
    }

    @Test func urlAtTheEdgeFollowedByAnUnrelatedLineIsNotJoined() {
        #expect(urls([row(0, "see https://a.com/x"), row(1, " indented")], gridColumns: 19) == ["https://a.com/x"])
        #expect(urls([row(0, "see https://a.com/x"), row(1, "https://b.com")], gridColumns: 19)
            == ["https://a.com/x", "https://b.com"])
        #expect(urls([row(0, "see https://a.com/x"), row(1, "www.b.com/y")], gridColumns: 19)
            == ["https://a.com/x", "https://www.b.com/y"])
        #expect(urls([row(0, "see https://a.com/x"), row(1, "Next steps follow")], gridColumns: 19) == ["https://a.com/x"])
        #expect(urls([row(0, "see https://a.com/x"), row(1, "Done.")], gridColumns: 19) == ["https://a.com/x"])
        #expect(urls([row(0, "│https://a.com/x│"), row(1, "│ indented     │")], gridColumns: 17) == ["https://a.com/x"])
    }

    @Test func uppercaseThatIsNotProseStillJoins() {
        #expect(urls([row(0, "see https://a.com/x/"), row(1, "README.md here")], gridColumns: 20)
            == ["https://a.com/x/README.md"])
    }

    @Test func urlEndingBeforeTheEdgeIsNotJoined() {
        #expect(urls([row(0, "see https://a.com/x"), row(1, "continued")], gridColumns: 20) == ["https://a.com/x"])
        #expect(urls([row(0, "│https://a.com/x │"), row(1, "│continued      │")], gridColumns: 18) == ["https://a.com/x"])
        #expect(urls([row(0, "see https://a.com/x ok"), row(1, "continued")], gridColumns: 22) == ["https://a.com/x"])
    }

    @Test func continuationWithTrailingPunctuationAndProse() {
        let rows = [row(0, "see https://example.com/lo"), row(1, "ng/path. Then more (text).")]
        let links = LinkDetector(gridColumns: 26).links(in: rows)
        #expect(links.map(\.url) == ["https://example.com/long/path"])
        #expect(links.first?.segments == [LinkSegment(row: 0, columns: 4..<26), LinkSegment(row: 1, columns: 0..<7)])
        // A continuation that is only punctuation joins nothing.
        let dot = LinkDetector(gridColumns: 15).links(in: [row(0, "see https://a.b"), row(1, ". Next")])
        #expect(dot == [TerminalLink(url: "https://a.b", segments: [LinkSegment(row: 0, columns: 4..<15)], source: .detected)])
        // Brackets still balance across the join.
        #expect(urls([row(0, "(see https://x.org/lo"), row(1, "ng) and more")], gridColumns: 21) == ["https://x.org/long"])
    }

    @Test func unflaggedWrapWithWideCharactersBeforeTheURL() {
        // 日本 occupy columns 0-1 and 2-3; the space is column 4; the URL fills 5-20.
        let text = "日本 https://a.com/xy"
        let columns = [0, 2, 4] + Array(5..<21)
        let rows = [row(0, text, columns: columns), row(1, "z/q end")]
        let links = LinkDetector(gridColumns: 21).links(in: rows)
        #expect(links.map(\.url) == ["https://a.com/xyz/q"])
        #expect(links.first?.segments == [LinkSegment(row: 0, columns: 5..<21), LinkSegment(row: 1, columns: 0..<3)])
    }

    @Test func hitTestingTheUnflaggedContinuation() {
        let rows = [row(0, "see https://exam"), row(1, "ple.com/a?q=https://in.ner ok")]
        let detector = LinkDetector(gridColumns: 16)
        #expect(detector.link(atColumn: 2, row: 1, in: rows)?.url == "https://example.com/a?q=https://in.ner")
        #expect(detector.link(atColumn: 20, row: 1, in: rows)?.url == "https://example.com/a?q=https://in.ner",
                "the inner URL row 1 would find on its own is part of the joined link")
        #expect(detector.link(atColumn: 10, row: 0, in: rows)?.url == "https://example.com/a?q=https://in.ner")
        #expect(detector.link(atColumn: 28, row: 1, in: rows) == nil)
        #expect(detector.links(in: rows).count == 1)
    }

    @Test func optionOffKeepsTheOldBehaviour() {
        let detector = LinkDetector(gridColumns: 16, joinsUnflaggedWraps: false)
        let rows = [row(0, "see https://exam"), row(1, "ple.com/a ok")]
        #expect(detector.links(in: rows).map(\.url) == ["https://exam"])
        #expect(detector.link(atColumn: 2, row: 1, in: rows) == nil)
        // Flagged wraps still join.
        let flagged = [row(0, "see https://exam", wraps: true), row(1, "ple.com/a ok")]
        #expect(detector.links(in: flagged).map(\.url) == ["https://example.com/a"])
    }

    @Test func flaggedWrapsAreUnchangedWithTheOptionOn() {
        // A flagged row is never also joined by the heuristic.
        let rows = [row(0, "see https://exam", wraps: true), row(1, "ple.com/a ok")]
        let on = LinkDetector(gridColumns: 16).links(in: rows)
        let off = LinkDetector(gridColumns: 16, joinsUnflaggedWraps: false).links(in: rows)
        #expect(on == off)
    }

    @Test func absolutePositionedRepaintWithTheRealEngine() throws {
        // As Mosh or Zellij repaint: move the cursor to each row and print;
        // the engine never soft-wraps, so no row is flagged.
        let (engine, _) = try makeEngine(cols: 20, rows: 4)
        engine.feed("\(esc)[1;1Hsee https://example.\(esc)[2;1Hcom/a/long/path ok\(esc)[3;1H$ ")
        let rows = engine.text(inViewportRows: 0..<4)
        #expect(!rows[0].wrapsToNextRow)
        let detector = LinkDetector(gridColumns: 20)
        let link = try #require(detector.link(atColumn: 3, row: 1, in: engine))
        #expect(link.url == "https://example.com/a/long/path")
        #expect(link.segments == [LinkSegment(row: 0, columns: 4..<20), LinkSegment(row: 1, columns: 0..<15)])
        #expect(LinkDetector(gridColumns: 20, joinsUnflaggedWraps: false).link(atColumn: 3, row: 1, in: engine) == nil)
    }

    @Test func zellijPaneRepaintWithTheRealEngine() throws {
        // A 12-column pane framed by │ at columns 0 and 13, another pane after it.
        let (engine, _) = try makeEngine(cols: 22, rows: 3)
        engine.feed("\(esc)[1;1H│https://exam││top   │")
        engine.feed("\(esc)[2;1H│ple.com/a   ││load  │")
        engine.feed("\(esc)[3;15H\(esc)[2;2H")
        let detector = LinkDetector(gridColumns: 22)
        let link = try #require(detector.link(atColumn: 5, row: 1, in: engine))
        #expect(link.url == "https://example.com/a")
        #expect(link.segments == [LinkSegment(row: 0, columns: 1..<13), LinkSegment(row: 1, columns: 1..<10)])
    }
}
