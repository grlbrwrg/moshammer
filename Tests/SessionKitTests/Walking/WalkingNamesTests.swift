import Testing

@testable import SessionKit

@Suite struct WalkingNamesTests {
    private func pane(_ id: Int, tab: String, title: String) -> ZellijPane {
        ZellijPane(id: "terminal_\(id)", tabName: tab, title: title)
    }

    @Test func aTabNameThatIsUniqueIsTheName() {
        let names = WalkingNames.defaults(for: [
            pane(0, tab: "backend", title: "✳ Fix the login flow"),
            pane(1, tab: "frontend", title: "⠋ Polish the settings screen today"),
        ])
        #expect(names == ["backend", "frontend"])
    }

    @Test func aSharedOrGenericTabNameGivesTheTitle() {
        let names = WalkingNames.defaults(for: [
            pane(0, tab: "work", title: "✳ Fix the login flow"),
            pane(1, tab: "work", title: "⠋ Polish the settings screen today"),
            pane(2, tab: "Tab #3", title: "✳ Release notes"),
        ])
        #expect(names == ["Fix the login", "Polish the settings", "Release notes"])
    }

    @Test func namesAreDistinctAndSpeakable() {
        let names = WalkingNames.defaults(for: [
            pane(0, tab: "Tab #1", title: "✳ Claude Code"),
            pane(1, tab: "Tab #2", title: "✳ Claude Code"),
            pane(2, tab: "Tab #3", title: "claude code"),
            pane(3, tab: "Tab #4", title: "✳"),
            pane(4, tab: "", title: ""),
        ])
        #expect(names == ["Claude Code", "Claude Code two", "claude code three", "Agent", "Agent two"])
    }

    @Test func uniqueKeepsTheFirstAndCountsPastTaken() {
        #expect(WalkingNames.unique(["Dev", "dev", "Dev two", " ", "!!"]) == ["Dev", "dev two", "Dev two two", "Agent", "Agent two"])
        #expect(WalkingNames.unique(Array(repeating: "a", count: 12)).last == "a 12")
    }

    @Test func genericTabNames() {
        #expect(WalkingNames.isGenericTabName("Tab #12"))
        #expect(!WalkingNames.isGenericTabName("Tab #"))
        #expect(!WalkingNames.isGenericTabName("Tab two"))
        #expect(!WalkingNames.isGenericTabName("My Tab #1"))
    }
}
