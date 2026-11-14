import Foundation

/// What an agent is doing, as walking mode shows and says it.
public enum WalkingActivity: Equatable, Sendable {
    case working
    /// It asks the user something (a permission).
    case askingPermission
    case idle

    init(_ status: ClaudeStatus) {
        switch status {
        case .busy: self = .working
        case .waiting: self = .askingPermission
        case .idle: self = .idle
        }
    }
}

/// What is typed for a dictated message (ADR 0023).
public enum WalkingMessage {
    /// Appended to every message sent by voice, so that the agent knows how its reply is
    /// taken in. Every message, not once per walk: the agent may have compacted its
    /// context, and messages typed by hand stay as they are.
    public static let hint =
        "(Sent by voice on a walk: your reply is read aloud to me, so keep it short and plain.)"

    public static func outgoing(_ message: String) -> String {
        message + " " + hint
    }
}

/// An agent's Markdown as a voice should say it (ADR 0023): everything it wrote except
/// code blocks, without the marks that only mean something to the eye.
public enum WalkingSpeech {
    /// One string per paragraph, list item, heading or table row.
    public static func paragraphs(markdown: String) -> [String] {
        var result: [String] = []
        var current: [String] = []
        var fence: Character?

        func flush() {
            let text = current.joined(separator: " ")
            current = []
            if text.contains(where: { $0.isLetter || $0.isNumber }) { result.append(text) }
        }

        for raw in markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if let open = fence {
                if line.hasPrefix(String(repeating: open, count: 3)) { fence = nil }
                continue
            }
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                flush()
                fence = line.first
                continue
            }
            if line.isEmpty || isRule(line) {
                flush()
                continue
            }
            if line.hasPrefix("|") {
                flush()
                let cells = line.split(separator: "|").map { inline(String($0)) }.filter { !$0.isEmpty }
                // The row of dashes under a table's head says nothing.
                if cells.contains(where: { $0.contains(where: \.isLetter) || $0.contains(where: \.isNumber) }) {
                    result.append(cells.joined(separator: ", ") + ".")
                }
                continue
            }
            var text = Substring(line)
            var startsBlock = false
            while text.hasPrefix(">") { text = text.dropFirst().drop(while: { $0 == " " }) }
            if text.hasPrefix("#") {
                text = text.drop(while: { $0 == "#" }).drop(while: { $0 == " " })
                flush()
                var heading = inline(String(text))
                if let last = heading.last, !".!?:".contains(last) { heading += "." }
                if heading.contains(where: \.isLetter) { result.append(heading) }
                continue
            }
            if let first = text.first, "-*+•".contains(first), text.dropFirst().first == " " {
                text = text.dropFirst(2)
                if text.hasPrefix("[ ] ") || text.hasPrefix("[x] ") || text.hasPrefix("[X] ") { text = text.dropFirst(4) }
                startsBlock = true
            } else if let dot = text.firstIndex(where: { $0 == "." || $0 == ")" }),
                      dot != text.startIndex, text[..<dot].allSatisfy(\.isNumber),
                      text[text.index(after: dot)...].hasPrefix(" ") {
                // "3. " stays: the number is said.
                startsBlock = true
            }
            if startsBlock { flush() }
            let spoken = inline(String(text))
            if !spoken.isEmpty { current.append(spoken) }
        }
        flush()
        return result
    }

    private static func isRule(_ line: String) -> Bool {
        line.count >= 3 && line.allSatisfy({ "-*_= ".contains($0) }) && line.contains(where: { $0 != " " })
    }

    /// One line without emphasis marks and backticks; a link is its label, a bare address
    /// "a link".
    static func inline(_ line: String) -> String {
        var out = ""
        var index = line.startIndex
        while index < line.endIndex {
            let character = line[index]
            let rest = line[index...]
            if character == "!" || character == "[" {
                // [label](target) and ![label](target)
                let open = character == "!" ? line.index(after: index) : index
                if open < line.endIndex, line[open] == "[",
                   let close = line[open...].firstIndex(of: "]"),
                   line.index(after: close) < line.endIndex, line[line.index(after: close)] == "(",
                   let end = line[close...].firstIndex(of: ")") {
                    out += line[line.index(after: open)..<close]
                    index = line.index(after: end)
                    continue
                }
            }
            if rest.hasPrefix("http://") || rest.hasPrefix("https://") {
                var end = rest.firstIndex(where: { $0.isWhitespace || $0 == ")" || $0 == ">" }) ?? line.endIndex
                // The full stop after an address ends the sentence, not the address.
                while end > index, ".,;:!?".contains(line[line.index(before: end)]) { end = line.index(before: end) }
                out += "a link"
                index = end
                continue
            }
            if "*`~".contains(character) {
                index = line.index(after: index)
                continue
            }
            if character == "_" {
                // Emphasis, not the underscore inside a name.
                let before = out.last
                let after = line.index(after: index) < line.endIndex ? line[line.index(after: index)] : nil
                let inWord = (before.map { $0.isLetter || $0.isNumber } ?? false)
                    && (after.map { $0.isLetter || $0.isNumber } ?? false)
                if !inWord {
                    index = line.index(after: index)
                    continue
                }
            }
            out.append(character)
            index = line.index(after: index)
        }
        return out.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// Follows one agent and says what is new (ADR 0023).
public struct WalkingPaneWatcher: Sendable {
    public enum Event: Equatable, Sendable {
        /// The agent said this: one paragraph, ready to be spoken.
        case said(String)
        /// The agent asks the user something (once per question).
        case waiting
        /// The agent's turn is over. `spoke`: it said something in it.
        case finished(spoke: Bool)
    }

    /// The turn counts as over when the agent has been idle for this long with nothing
    /// new said: the last words of a reply can reach the conversation file a moment
    /// after the status changes.
    public static let settleTime = 1.5

    public private(set) var activity = WalkingActivity.idle

    private var started = false
    /// Work was seen since the last report of an end.
    private var workPending = false
    private var saidSinceWork = false
    private var idleSince: Double?
    private var waitingReported = false

    public init() {}

    /// When `tick` wants to be called next; `nil` when nothing is pending.
    public var deadline: Double? {
        guard self.workPending, let idleSince else { return nil }
        return idleSince + Self.settleTime
    }

    public mutating func handle(status: ClaudeStatus, time: Double) -> [Event] {
        let activity = WalkingActivity(status)
        defer { self.activity = activity }
        if !self.started {
            // How the agent is found when the walk begins is not news.
            self.started = true
            self.workPending = activity != .idle
            self.waitingReported = activity == .askingPermission
            self.idleSince = nil
            return []
        }
        switch activity {
        case .working:
            self.workPending = true
            self.idleSince = nil
            self.waitingReported = false
        case .askingPermission:
            self.workPending = true
            self.idleSince = nil
            if !self.waitingReported {
                self.waitingReported = true
                return [.waiting]
            }
        case .idle:
            self.waitingReported = false
            if self.workPending { self.idleSince = time }
        }
        return self.tick(time: time)
    }

    /// The agent wrote `markdown`.
    public mutating func handle(said markdown: String, time: Double) -> [Event] {
        let paragraphs = WalkingSpeech.paragraphs(markdown: markdown)
        // A turn shorter than the host's polling shows no "busy" at all.
        self.workPending = true
        if self.activity == .idle { self.idleSince = time }
        guard !paragraphs.isEmpty else { return [] }
        self.saidSinceWork = true
        return paragraphs.map(Event.said)
    }

    /// The stream was started again: the next status is taken as old, like the first.
    public mutating func restart() {
        self.started = false
    }

    public mutating func tick(time: Double) -> [Event] {
        guard self.workPending, let idleSince, time >= idleSince + Self.settleTime else { return [] }
        self.workPending = false
        self.idleSince = nil
        defer { self.saidSinceWork = false }
        return [.finished(spoke: self.saidSinceWork)]
    }
}
