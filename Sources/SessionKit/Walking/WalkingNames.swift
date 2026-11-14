import Foundation

/// How agents are called aloud (ADR 0023): the names the start screen proposes for the
/// listed panes, and making the chosen ones distinct. A name is what the app says before a
/// read-out and what the user says to address the agent, so it must have words a voice
/// can say and a recogniser can hear.
public enum WalkingNames {
    /// Used when a pane offers nothing that can be said.
    public static let fallback = "Agent"

    /// A name for every pane, in order, all distinct.
    ///
    /// The tab's name, when no other listed pane is in a tab of that name and it is not
    /// Zellij's own `Tab #3`; else the pane's title without Claude Code's `✳` or spinner
    /// glyph, at most three words.
    public static func defaults(for panes: [ZellijPane]) -> [String] {
        var tabCounts: [String: Int] = [:]
        for pane in panes { tabCounts[speakable(pane.tabName), default: 0] += 1 }
        let names = panes.map { pane -> String in
            let tab = speakable(pane.tabName)
            if !tab.isEmpty, tabCounts[tab] == 1, !isGenericTabName(pane.tabName) { return tab }
            let title = shortened(speakable(pane.title), words: 3)
            return title.isEmpty ? fallback : title
        }
        return unique(names)
    }

    /// The names with a number word after every repetition of an earlier one ("Backend",
    /// "Backend two"), compared the way the coordinator compares names: by their words,
    /// without case. A name without any word becomes `fallback`.
    public static func unique(_ names: [String]) -> [String] {
        var taken: Set<[String]> = []
        return names.map { raw in
            var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if WalkingCoordinator.words(name).isEmpty { name = fallback }
            var candidate = name
            var number = 2
            while taken.contains(WalkingCoordinator.words(candidate)) {
                candidate = name + " " + numberWord(number)
                number += 1
            }
            taken.insert(WalkingCoordinator.words(candidate))
            return candidate
        }
    }

    /// `Tab #1`: the name Zellij gives a tab that was never named.
    static func isGenericTabName(_ name: String) -> Bool {
        let words = name.split(separator: " ")
        guard words.count == 2, words[0] == "Tab", words[1].hasPrefix("#") else { return false }
        return !words[1].dropFirst().isEmpty && words[1].dropFirst().allSatisfy(\.isNumber)
    }

    /// The text from its first letter or digit on (drops `✳ `, a spinner glyph, bullets),
    /// with single spaces.
    static func speakable(_ text: String) -> String {
        text.drop(while: { !($0.isLetter || $0.isNumber) })
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    static func shortened(_ text: String, words: Int) -> String {
        text.split(separator: " ").prefix(words).joined(separator: " ")
    }

    static func numberWord(_ number: Int) -> String {
        let words = ["two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"]
        return (2...10).contains(number) ? words[number - 2] : String(number)
    }
}
