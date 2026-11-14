import Foundation

/// The convention between walking mode and an agent (ADR 0023): the agent ends its reply
/// with a short summary between two marker lines, and only that is read aloud.
public enum WalkingMarker {
    public static let begin = "<<say"
    public static let end = "say>>"

    /// Appended to every message sent by voice. Every message, not once per walk: the
    /// agent may have compacted its context, and messages typed by hand stay as they are.
    ///
    /// The markers are named inside quotes and mid-sentence, so that the echo of this very
    /// text on the agent's screen never has a marker alone on a row, however it is wrapped.
    public static let instruction =
        "(Walking mode: I am listening, not reading. End your reply with a summary of at most three "
        + "short sentences in plain spoken English, without code, paths or symbols, on its own lines "
        + "between a line \"\(begin)\" and a line \"\(end)\".)"

    /// The text typed for a dictated `message`.
    public static func outgoing(_ message: String) -> String {
        message + " " + instruction
    }
}

/// What walking mode reads off one frame of a pane.
public struct WalkingScreen: Equatable, Sendable {
    public enum Activity: Equatable, Sendable {
        /// The agent's spinner row is on screen.
        case working
        /// A permission question is on screen.
        case askingPermission
        /// Neither.
        case idle
    }

    /// The complete summaries in the frame, top to bottom, ready to be spoken.
    public var summaries: [String]
    public var activity: Activity

    public init(summaries: [String], activity: Activity) {
        self.summaries = summaries
        self.activity = activity
    }

    public init(viewport: [String]) {
        let rows = viewport.map(Self.content)
        self.summaries = Self.summaries(in: rows)
        self.activity = Self.activity(in: rows)
    }

    /// A summary is spoken at most this long; an agent that ignores "three short
    /// sentences" must not talk for minutes.
    public static let maxSummaryCharacters = 600

    /// A row without its padding and without the bullet an agent puts before the first
    /// row of a reply (Claude Code: `●`, formerly `⏺`).
    static func content(_ row: String) -> String {
        var text = Substring(row).drop(while: \.isWhitespace)
        if let first = text.first, first == "●" || first == "⏺" {
            text = text.dropFirst().drop(while: \.isWhitespace)
        }
        while let last = text.last, last.isWhitespace { text.removeLast() }
        return String(text)
    }

    /// The blocks between a row that is exactly the begin marker and the next row that is
    /// exactly the end marker. A block still open at the bottom is not complete yet.
    static func summaries(in rows: [String]) -> [String] {
        var result: [String] = []
        var open: [String]?
        for row in rows {
            if row == WalkingMarker.begin {
                open = []
            } else if row == WalkingMarker.end {
                if let lines = open {
                    let text = spoken(lines)
                    if !text.isEmpty { result.append(text) }
                }
                open = nil
            } else {
                open?.append(row)
            }
        }
        return result
    }

    /// Rows of a block as one utterance: the agent's TUI wraps sentences, so rows are
    /// joined with spaces; what a voice would read as noise is removed.
    static func spoken(_ lines: [String]) -> String {
        let joined = lines.filter { !$0.isEmpty }.joined(separator: " ")
        var out = ""
        var lastWasSpace = true
        for character in joined {
            if "*_`#>|~".contains(character) { continue }
            if character.isWhitespace {
                if !lastWasSpace { out.append(" ") }
                lastWasSpace = true
            } else {
                out.append(character)
                lastWasSpace = false
            }
        }
        if out.last == " " { out.removeLast() }
        guard out.count > maxSummaryCharacters else { return out }
        let cut = out.prefix(maxSummaryCharacters)
        // End on a sentence when one ends in the second half; else on a word.
        if let stop = cut.lastIndex(where: { ".!?".contains($0) }),
           cut.distance(from: cut.startIndex, to: stop) > maxSummaryCharacters / 2 {
            return String(cut[...stop])
        }
        if let space = cut.lastIndex(of: " ") { return String(cut[..<space]) + " …" }
        return String(cut)
    }

    /// Claude Code 2.1, as recorded with `zellij subscribe`:
    /// - while it works, a row `✻ Herding… (4s · thinking)`: one glyph, a capitalised word,
    ///   an ellipsis. (After the turn the row reads `✻ Brewed for 8s`: no ellipsis.)
    /// - a permission question: a row `Do you want to …?` with the options below it, the
    ///   first one `❯ 1. Yes`.
    ///
    /// Only the lower part of the frame counts: older turns scroll up, not down.
    static func activity(in rows: [String]) -> Activity {
        let tail = rows.suffix(30)
        if let question = tail.lastIndex(where: { $0.hasPrefix("Do you want to ") && $0.hasSuffix("?") }),
           tail[tail.index(after: question)...].prefix(4).contains(where: isFirstOption) {
            return .askingPermission
        }
        return tail.contains(where: isSpinner) ? .working : .idle
    }

    static func isFirstOption(_ row: String) -> Bool {
        row.hasPrefix("❯ 1.") || row.hasPrefix("> 1.") || row.hasPrefix("1. Yes")
    }

    static func isSpinner(_ row: String) -> Bool {
        let parts = row.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[0].count == 1, let glyph = parts[0].first,
              !glyph.isLetter, !glyph.isNumber
        else { return false }
        let word = parts[1]
        guard word.hasSuffix("…"), word.count >= 4, let first = word.first, first.isUppercase else { return false }
        return word.dropLast().allSatisfy(\.isLetter)
    }
}

/// Follows one pane and says what is new in it (ADR 0023).
///
/// Zellij sends whole frames, many per second while the agent works; the same summary is
/// in every frame until it scrolls away. This keeps what was already reported.
public struct WalkingPaneWatcher: Sendable {
    public enum Event: Equatable, Sendable {
        /// A summary appeared that was not on screen before.
        case summary(String)
        /// The agent asks for a permission (once per question).
        case askingPermission
        /// The agent stopped working and no summary came with it.
        case finishedSilently
    }

    /// The agent counts as finished when it has shown no spinner and its screen has not
    /// changed for this long. Between two tool calls the spinner is gone for a frame or
    /// two; while Claude Code writes out a long reply it shows no spinner at all for many
    /// seconds, but the screen changes several times a second (recorded with 2.1.325).
    public static let settleTime = 2.0

    public private(set) var activity: WalkingScreen.Activity = .idle
    /// The latest summary of this pane, for "repeat".
    public private(set) var lastSummary: String?

    /// Summaries already reported, newest last.
    private var reported: [String] = []
    private var started = false
    /// Work was seen since the last report of an end.
    private var workPending = false
    private var summarySinceWork = false
    /// Since when there is no spinner and the screen is still.
    private var idleSince: Double?
    private var lastRows: [String] = []
    private var permissionReported = false

    public init() {}

    /// When `tick` wants to be called next; `nil` when nothing is pending.
    public var deadline: Double? {
        guard self.workPending, let idleSince else { return nil }
        return idleSince + Self.settleTime
    }

    public mutating func handle(viewport: [String], isInitial: Bool, time: Double) -> [Event] {
        let screen = WalkingScreen(viewport: viewport)
        var events: [Event] = []
        let rows = viewport.map(WalkingScreen.content)
        let changed = rows != self.lastRows
        self.lastRows = rows

        if !self.started || isInitial {
            // What is on screen when the walk begins is old: not read out.
            self.started = true
            self.remember(screen.summaries)
            self.lastSummary = screen.summaries.last ?? self.lastSummary
            self.activity = screen.activity
            self.workPending = screen.activity == .working
            self.permissionReported = screen.activity == .askingPermission
            self.idleSince = nil
            return []
        }

        // A new stretch of work: a summary from before it does not count for its end.
        if screen.activity == .working, !self.workPending { self.summarySinceWork = false }
        for summary in screen.summaries where !self.reported.contains(summary) {
            events.append(.summary(summary))
            self.lastSummary = summary
            self.summarySinceWork = true
        }
        self.remember(screen.summaries)

        switch screen.activity {
        case .working:
            self.workPending = true
            self.idleSince = nil
            self.permissionReported = false
        case .askingPermission:
            self.idleSince = nil
            if !self.permissionReported {
                self.permissionReported = true
                events.append(.askingPermission)
            }
        case .idle:
            self.permissionReported = false
            // A reply that is still being written is not the end of the work.
            if self.workPending, self.idleSince == nil || changed { self.idleSince = time }
        }
        self.activity = screen.activity
        return events + self.tick(time: time)
    }

    /// The stream was started again: the next frame is taken as old, like the first.
    /// What was reported stays reported.
    public mutating func restart() {
        self.started = false
    }

    public mutating func tick(time: Double) -> [Event] {
        guard self.workPending, let idleSince, time >= idleSince + Self.settleTime else { return [] }
        self.workPending = false
        self.idleSince = nil
        defer { self.summarySinceWork = false }
        return self.summarySinceWork ? [] : [.finishedSilently]
    }

    private mutating func remember(_ summaries: [String]) {
        for summary in summaries where !self.reported.contains(summary) {
            self.reported.append(summary)
        }
        if self.reported.count > 32 { self.reported.removeFirst(self.reported.count - 32) }
    }
}
