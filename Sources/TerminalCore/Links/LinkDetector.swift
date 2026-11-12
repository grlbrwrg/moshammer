/// The cells of a link on one viewport row.
public struct LinkSegment: Hashable, Sendable {
    public var row: Int
    /// Grid columns, half-open. A wide character's right half is included.
    public var columns: Range<Int>

    public init(row: Int, columns: Range<Int>) {
        self.row = row
        self.columns = columns
    }
}

/// A link found in the viewport.
public struct TerminalLink: Hashable, Sendable {
    public enum Source: Hashable, Sendable {
        /// Recognised in the text by `LinkDetector`.
        case detected
        /// An OSC 8 hyperlink set by the remote program.
        case hyperlink
    }

    /// The URL to open. Bare `www.` links get `https://` prepended. OSC 8
    /// targets are returned as the program set them: the host decides which
    /// schemes it opens.
    public var url: String
    /// The cells it covers, in reading order; more than one when it wraps.
    public var segments: [LinkSegment]
    public var source: Source

    public init(url: String, segments: [LinkSegment], source: Source) {
        self.url = url
        self.segments = segments
        self.source = source
    }

    public func contains(column: Int, row: Int) -> Bool {
        segments.contains { $0.row == row && $0.columns.contains(column) }
    }
}

/// Finds URLs in terminal text (PLAN M4), using the standard library's
/// `Regex` (Swift 5.7+, available on Linux and iOS 16+; no
/// NSRegularExpression or NSDataDetector).
///
/// Rules:
/// - Schemes: `http://`, `https://`, `ftp://`, `file://`, `ssh://`,
///   `mailto:`, and bare `www.host.tld` (opened as `https://`). Plain
///   `foo.bar` is not a link. Schemes are case-insensitive. A scheme or `www.`
///   glued to a preceding letter, digit or `.`, `-`, `_`, `@`, `/` does not
///   start a link.
/// - URL characters: ASCII letters, digits, ``-._~:/?#[]@!$&'()*+,;=%``, and
///   non-ASCII letters and digits (IRIs). Anything else (spaces, quotes `"`,
///   `<>`, backticks, box-drawing borders such as Zellij's `│`) ends a URL.
/// - Soft-wrapped rows (`wrapsToNextRow`) are joined into one logical line,
///   so a URL continues across the wrap. With `gridColumns` known, blank
///   cells at the end of a wrapped row count as spaces.
/// - Unflagged wraps (`joinsUnflaggedWraps`, on by default). Mosh and Zellij
///   repaint with absolute cursor positioning, so the engine never sees a
///   soft wrap. A URL is then continued onto row N+1 only when all hold:
///   1. Row N has no wrap flag, and the URL's run of URL characters (before
///      trailing-punctuation trimming) ends at the row's right edge: its last
///      cell is directly followed by a vertical box-drawing border
///      (`│┃║┆┇┊┋╎╏`, anything may follow the border), or it fills the last
///      grid column (`gridColumns` must be known) with nothing after it. A
///      URL followed by a blank before the edge ended naturally.
///   2. The left edge is the column after the nearest vertical border left
///      of the URL on row N, else column 0. If it is after a border, row N+1
///      has a vertical border in that same column.
///   3. Row N+1 has a URL character exactly at the left edge (no leading
///      blank). Its run of URL characters from there is the continuation.
///   4. The continuation does not start a new link (`scheme://`, `mailto:`,
///      `www.`) and is not a capitalised word of prose (`Next`, `Done.`:
///      one uppercase letter, then only lowercase letters, then optional
///      `.,:;!?`).
///   5. Further rows follow while each continuation reaches the same right
///      edge, its row has no wrap flag, and the next row passes 2–4.
///   The joined text then goes through the usual bracket and trailing-
///   punctuation trimming; when that cuts back into row N, nothing is
///   joined. Each row gets its own segment, so a tap on any row hits the
///   link; a link that row N+1 would yield on its own and that overlaps the
///   continuation is dropped. Known false positives: a URL that happens to
///   end exactly at the edge, followed by a line that starts with a
///   lowercase word or other URL characters at the left edge (a shell
///   prompt such as `me@host:~$`). Known false negatives: a continuation
///   that is a capitalised word (`…/wiki/` + `Swift`), a wide character as
///   the URL's last cell in the last grid column, unknown `gridColumns`
///   without a right border.
/// - Brackets: the URL ends before the first `)` or `]` without a matching
///   opener inside the URL, so `(see http://x.y/a)` and markdown
///   `[t](http://x.y/a)` work while `…/Foo_(bar)` keeps its parenthesis.
/// - Trailing `.,:;!?` are dropped, and a trailing `'` when the URL has an
///   odd number of them; repeated until stable.
public struct LinkDetector: Sendable {
    /// The terminal width, to pad wrapped rows whose trailing cells are
    /// blank. `nil`: no padding.
    public var gridColumns: Int?
    /// Continue a URL onto the next row without a soft-wrap flag when it
    /// fills its row (or pane) to the right edge; see the type's rules.
    public var joinsUnflaggedWraps: Bool

    public init(gridColumns: Int? = nil, joinsUnflaggedWraps: Bool = true) {
        self.gridColumns = gridColumns
        self.joinsUnflaggedWraps = joinsUnflaggedWraps
    }

    /// All detected (not OSC 8) links in `rows`, in reading order.
    public func links(in rows: [TerminalTextRow]) -> [TerminalLink] {
        let lines = logicalLines(rows)
        guard joinsUnflaggedWraps else { return lines.flatMap { links(inLine: $0, rows: nil) } }
        var rowInfo: [Int: RowInfo] = [:]
        for row in rows { rowInfo[row.row] = RowInfo(cells: cells(of: row), wraps: row.wrapsToNextRow) }
        var results: [TerminalLink] = []
        // Cells taken by earlier links: a continuation row also yields its
        // own links, which must not overlap the joined URL.
        var claimed: [Int: [Range<Int>]] = [:]
        for line in lines {
            for link in links(inLine: line, rows: rowInfo) {
                let overlaps = link.segments.contains { segment in
                    claimed[segment.row, default: []].contains { $0.overlaps(segment.columns) }
                }
                guard !overlaps else { continue }
                results.append(link)
                for segment in link.segments { claimed[segment.row, default: []].append(segment.columns) }
            }
        }
        return results
    }

    /// The link at a viewport cell. An OSC 8 hyperlink (from
    /// `hyperlinkURI(column, row)`) takes precedence over detected text; its
    /// segments are the contiguous cells of that logical line with the same
    /// target.
    public func link(
        atColumn column: Int, row: Int, in rows: [TerminalTextRow],
        hyperlinkURI: (_ column: Int, _ row: Int) -> String? = { _, _ in nil }
    ) -> TerminalLink? {
        if let uri = hyperlinkURI(column, row), !uri.isEmpty {
            let line = logicalLines(rows).first { line in line.cells.contains { $0.row == row } }
            let segments = line.map { hyperlinkSegments(uri: uri, column: column, row: row, line: $0, hyperlinkURI: hyperlinkURI) }
            return TerminalLink(url: uri, segments: segments ?? [LinkSegment(row: row, columns: column..<(column + 1))], source: .hyperlink)
        }
        // All rows: a link joined across an unflagged wrap belongs to the
        // logical line of its first row.
        return links(in: rows).first { $0.contains(column: column, row: row) }
    }

    /// Hit-tests the live viewport of an engine.
    public func link(atColumn column: Int, row: Int, in engine: any TerminalEngine) -> TerminalLink? {
        let rows = engine.text(inViewportRows: 0..<engine.size.rows)
        return link(atColumn: column, row: row, in: rows) { engine.hyperlinkURI(atViewportColumn: $0, row: $1) }
    }

    // MARK: Logical lines

    struct Cell {
        var character: Character
        var row: Int
        var column: Int
        /// Columns the character covers (2 for a wide character).
        var width: Int
    }

    struct Line {
        var cells: [Cell]
    }

    /// One viewport row's cells, for joining unflagged wraps.
    struct RowInfo {
        var cells: [Cell]
        var wraps: Bool
    }

    func logicalLines(_ rows: [TerminalTextRow]) -> [Line] {
        var lines: [Line] = []
        var current: [Cell] = []
        var previous: TerminalTextRow?
        for row in rows {
            if let previous, !(previous.wrapsToNextRow && row.row == previous.row + 1) {
                lines.append(Line(cells: current))
                current = []
            }
            let rowCells = cells(of: row)
            current.append(contentsOf: rowCells)
            if row.wrapsToNextRow, let gridColumns {
                // Blank cells at the end of a wrapped row were dropped by the
                // engine; they still separate words.
                let end = rowCells.last.map { $0.column + $0.width } ?? 0
                if end < gridColumns {
                    current.append(Cell(character: " ", row: row.row, column: end, width: 1))
                }
            }
            previous = row
        }
        if previous != nil { lines.append(Line(cells: current)) }
        return lines
    }

    private func cells(of row: TerminalTextRow) -> [Cell] {
        let characters = Array(row.text)
        var result: [Cell] = []
        result.reserveCapacity(characters.count)
        for (index, character) in characters.enumerated() {
            let column = index < row.columns.count ? row.columns[index] : (row.columns.last ?? -1) + 1 + index - row.columns.count
            // Width from the next character's column; the last one is narrow
            // unless a known grid width says otherwise (not knowable here).
            var width = 1
            if index + 1 < row.columns.count { width = max(1, row.columns[index + 1] - column) }
            result.append(Cell(character: character, row: row.row, column: column, width: width))
        }
        return result
    }

    // MARK: Matching

    /// Where a link can start. Matched with Unicode-scalar semantics, so
    /// match bounds map back to cells even when neighbouring cells would
    /// merge into one grapheme in the joined string.
    nonisolated(unsafe) private static let startPattern =
        /(?i)(?:(?:https?|ftp|file|ssh):\/\/|mailto:|www\.)/.matchingSemantics(.unicodeScalar)

    private func links(inLine line: Line, rows: [Int: RowInfo]?) -> [TerminalLink] {
        let cells = line.cells
        guard !cells.isEmpty else { return [] }
        var scalars = String.UnicodeScalarView()
        var cellOfScalar: [Int] = []
        for (index, cell) in cells.enumerated() {
            for scalar in cell.character.unicodeScalars {
                scalars.append(scalar)
                cellOfScalar.append(index)
            }
        }
        let text = String(scalars)
        let characters = cells.map(\.character)
        func cellIndex(_ index: String.Index) -> Int? {
            let offset = text.unicodeScalars.distance(from: text.unicodeScalars.startIndex, to: index)
            if offset == cellOfScalar.count { return cells.count }
            // Only bounds that fall on the first scalar of a cell.
            guard offset < cellOfScalar.count, offset == 0 || cellOfScalar[offset - 1] != cellOfScalar[offset]
            else { return nil }
            return cellOfScalar[offset]
        }

        var results: [TerminalLink] = []
        var consumed = 0
        for match in text.matches(of: Self.startPattern) {
            guard let start = cellIndex(match.range.lowerBound), let prefixEnd = cellIndex(match.range.upperBound),
                  start >= consumed else { continue }
            if start > 0, Self.gluesToScheme(characters[start - 1]) { continue }

            var end = prefixEnd
            while end < characters.count, Self.isURLCharacter(characters[end]) { end += 1 }
            // The URL's cells: the run on this line, plus any continuation on
            // following rows without a wrap flag. Trimming sees all of it.
            var urlCells = Array(cells[start..<end])
            if let rows { urlCells += continuation(of: urlCells, rows: rows) }
            let urlCharacters = urlCells.map(\.character)
            let urlEnd = Self.trimmed(urlCharacters, start: 0, end: urlCharacters.count)

            let prefixLength = prefixEnd - start
            let prefix = String(characters[start..<prefixEnd]).lowercased()
            guard urlEnd > prefixLength, Self.isPlausible(prefix: prefix, body: urlCharacters[prefixLength..<urlEnd])
            else { continue }

            var url = String(urlCharacters[..<urlEnd])
            if prefix == "www." { url = "https://" + url }
            results.append(TerminalLink(url: url, segments: segments(urlCells[..<urlEnd]), source: .detected))
            consumed = start + min(urlEnd, end - start)
        }
        return results
    }

    // MARK: Unflagged wraps

    /// The cells that continue `run` (a URL's run of URL characters ending
    /// a line) on the following rows when those rows were not flagged as
    /// soft-wrapped. Empty unless the rules in the type's doc comment hold.
    private func continuation(of run: [Cell], rows: [Int: RowInfo]) -> [Cell] {
        guard let last = run.last, let info = rows[last.row], !info.wraps,
              let firstOnRow = run.first(where: { $0.row == last.row }),
              let edge = rightEdge(after: last, in: info.cells)
        else { return [] }
        // The pane's left edge: after the nearest border left of the URL.
        let leftBorder = info.cells.last { $0.column < firstOnRow.column && Self.isVerticalBorder($0.character) }
        let left = leftBorder.map { $0.column + $0.width } ?? 0

        var result: [Cell] = []
        var row = last.row
        while let next = rows[row + 1] {
            if let leftBorder {
                guard next.cells.contains(where: { $0.column == leftBorder.column && Self.isVerticalBorder($0.character) })
                else { break }
            }
            let piece = Array(next.cells.drop { $0.column < left }.prefix { Self.isURLCharacter($0.character) })
            guard let first = piece.first, first.column == left, Self.mayContinue(piece.map(\.character)) else { break }
            result += piece
            guard !next.wraps, let pieceLast = piece.last, rightEdge(after: pieceLast, in: next.cells) == edge else { break }
            row += 1
        }
        return result
    }

    /// The column after `cell` when `cell` is the last usable one of its
    /// row: directly before a vertical border, or in the last grid column
    /// with nothing after it.
    private func rightEdge(after cell: Cell, in rowCells: [Cell]) -> Int? {
        let edge = cell.column + cell.width
        let following = rowCells.first { $0.column >= edge }
        if let following {
            return following.column == edge && Self.isVerticalBorder(following.character) ? edge : nil
        }
        return edge == gridColumns ? edge : nil
    }

    /// Vertical box-drawing lines, as multiplexers draw pane borders.
    private static let verticalBorders: Set<Character> = Set("│┃║┆┇┊┋╎╏")

    static func isVerticalBorder(_ character: Character) -> Bool {
        verticalBorders.contains(character)
    }

    /// Whether a row's leading run of URL characters may continue a URL: it
    /// does not start a new link and is not a capitalised word of prose.
    private static func mayContinue(_ characters: [Character]) -> Bool {
        if String(characters).prefixMatch(of: startPattern) != nil { return false }
        let word = characters.reversed().drop { ".,:;!?".contains($0) }.reversed()
        if let first = word.first, first.isUppercase, first.isLetter,
           word.dropFirst().allSatisfy({ $0.isLetter && $0.isLowercase }) {
            return false
        }
        return true
    }

    private static func gluesToScheme(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || ".-_@/".contains(character)
    }

    private static let asciiURLPunctuation: Set<Character> = Set("-._~:/?#[]@!$&'()*+,;=%")

    static func isURLCharacter(_ character: Character) -> Bool {
        if let ascii = character.asciiValue {
            let c = Character(Unicode.Scalar(ascii))
            return c.isLetter || c.isNumber || asciiURLPunctuation.contains(c)
        }
        return character.isLetter || character.isNumber
    }

    /// Cuts at the first unbalanced closing bracket, then drops trailing
    /// punctuation and unbalanced quotes until stable.
    private static func trimmed(_ characters: [Character], start: Int, end: Int) -> Int {
        var end = end
        var parens = 0, brackets = 0
        scan: for index in start..<end {
            switch characters[index] {
            case "(": parens += 1
            case "[": brackets += 1
            case ")":
                if parens == 0 { end = index; break scan }
                parens -= 1
            case "]":
                if brackets == 0 { end = index; break scan }
                brackets -= 1
            default: break
            }
        }
        while end > start {
            let last = characters[end - 1]
            if ".,:;!?".contains(last) {
                end -= 1
            } else if last == "'", characters[start..<end].filter({ $0 == "'" }).count % 2 == 1 {
                end -= 1
            } else {
                break
            }
        }
        return end
    }

    private static func isPlausible(prefix: String, body: ArraySlice<Character>) -> Bool {
        switch prefix {
        case "www.":
            // A host with at least one more dot-separated label: www.x.y
            let host = body.prefix { $0 != "/" && $0 != "?" && $0 != "#" && $0 != ":" }
            let labels = host.split(separator: ".", omittingEmptySubsequences: false)
            return labels.count >= 2 && labels.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }
        case "mailto:":
            return body.contains("@") && body.first != "@" && body.last != "@"
        case "file://":
            return !body.isEmpty
        default:
            return body.contains { $0.isLetter || $0.isNumber }
        }
    }

    private func segments(_ cells: ArraySlice<Cell>) -> [LinkSegment] {
        var result: [LinkSegment] = []
        for cell in cells {
            let range = cell.column..<(cell.column + cell.width)
            if let last = result.last, last.row == cell.row, last.columns.upperBound == range.lowerBound {
                result[result.count - 1].columns = last.columns.lowerBound..<range.upperBound
            } else {
                result.append(LinkSegment(row: cell.row, columns: range))
            }
        }
        return result
    }

    private func hyperlinkSegments(
        uri: String, column: Int, row: Int, line: Line, hyperlinkURI: (Int, Int) -> String?
    ) -> [LinkSegment] {
        // Cells of the logical line in order; extend from the tapped cell in
        // both directions while the target stays the same.
        let cells = line.cells
        guard let tapped = cells.firstIndex(where: { $0.row == row && ($0.column..<($0.column + $0.width)).contains(column) })
        else { return [LinkSegment(row: row, columns: column..<(column + 1))] }
        var lower = tapped
        while lower > 0, hyperlinkURI(cells[lower - 1].column, cells[lower - 1].row) == uri { lower -= 1 }
        var upper = tapped
        while upper + 1 < cells.count, hyperlinkURI(cells[upper + 1].column, cells[upper + 1].row) == uri { upper += 1 }
        return segments(cells[lower...upper])
    }
}
