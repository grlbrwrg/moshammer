import TerminalCore
import Testing

@testable import SessionKit

@Suite struct SessionListTests {
    private let t0 = ContinuousClock.now

    private func three() -> (SessionList, [SessionID]) {
        var list = SessionList()
        let a = list.add(profileID: "dev", name: "Dev box", now: t0)
        let b = list.add(profileID: "pi", name: "Pi", now: t0)
        let c = list.add(profileID: "dev", name: "Dev box", detail: "agents", now: t0)
        return (list, [a, b, c])
    }

    @Test func addingActivatesAndKeepsOrder() {
        let (list, ids) = three()
        #expect(list.entries.map(\.id) == ids)
        #expect(list.activeID == ids[2])
        #expect(Set(ids).count == 3)
        #expect(list.entries[2].title == "Dev box · agents")
        #expect(list.sessions(forProfile: "dev") == [ids[0], ids[2]])
        #expect(list.sessions(forProfile: "nope").isEmpty)
    }

    @Test func addingWithoutActivatingKeepsTheActiveSession() {
        var list = SessionList()
        let a = list.add(profileID: "a", name: "A", activate: false)
        #expect(list.activeID == a, "the only session is the active one")
        let b = list.add(profileID: "b", name: "B", activate: false)
        #expect(list.activeID == a)
        #expect(list.index(of: b) == 1)
    }

    @Test func nextAndPreviousWrapAround() {
        var (list, ids) = three()
        #expect(list.target(.next) == ids[0])
        #expect(list.target(.previous) == ids[1])
        list.activate(ids[0])
        #expect(list.target(.next) == ids[1])
        #expect(list.target(.previous) == ids[2])
    }

    @Test func indexIsOneBased() {
        let (list, ids) = three()
        #expect(list.target(.index(1)) == ids[0])
        #expect(list.target(.index(2)) == ids[1])
        #expect(list.target(.index(3)) == nil, "already the active session")
        #expect(list.target(.index(0)) == nil)
        #expect(list.target(.index(4)) == nil)
        #expect(list.target(.index(-1)) == nil)
    }

    @Test func switchingWithOneOrNoSessionGoesNowhere() {
        var list = SessionList()
        #expect(list.target(.next) == nil)
        #expect(list.target(.index(1)) == nil)
        list.add(profileID: "a", name: "A")
        #expect(list.target(.next) == nil)
        #expect(list.target(.previous) == nil)
        #expect(list.target(.index(1)) == nil)
    }

    @Test func removingTheActiveSessionActivatesItsNeighbour() {
        var (list, ids) = three()
        // Active is the last: the one before takes over.
        #expect(list.remove(ids[2]) == ids[1])
        // Active in front: the next one takes over.
        list.activate(ids[0])
        #expect(list.remove(ids[0]) == ids[1])
        #expect(list.remove(ids[1]) == nil)
        #expect(list.isEmpty)
        #expect(list.activeID == nil)
        #expect(!list.isActiveVisible)
    }

    @Test func removingAnotherSessionKeepsTheActiveOne() {
        var (list, ids) = three()
        #expect(list.remove(ids[0]) == ids[2])
        #expect(list.entries.map(\.id) == [ids[1], ids[2]])
        #expect(list.remove(SessionID(rawValue: 999)) == ids[2])
    }

    @Test func idsAreNeverReused() {
        var list = SessionList()
        let a = list.add(profileID: "a", name: "A")
        list.remove(a)
        let b = list.add(profileID: "a", name: "A")
        #expect(a != b)
    }

    @Test func badgesCollectOnlyForSessionsThatAreNotOnScreen() {
        var (list, ids) = three()
        list.setActiveVisible(true)
        let later = t0 + .seconds(30)

        list.noteOutput(ids[2], at: later)  // on screen
        #expect(list.entry(ids[2])?.hasBadge == false)
        #expect(list.entry(ids[2])?.lastActivity == later)
        #expect(!list.hasBackgroundBadge)

        list.noteOutput(ids[0], at: later)
        list.noteBell(ids[1], at: later)
        #expect(list.entry(ids[0])?.hasUnseenOutput == true)
        #expect(list.entry(ids[0])?.hasUnseenBell == false)
        #expect(list.entry(ids[1])?.hasUnseenBell == true)
        #expect(list.hasBackgroundBadge)

        // Showing a session clears its badge, not the others'.
        list.activate(ids[0])
        #expect(list.entry(ids[0])?.hasBadge == false)
        #expect(list.entry(ids[1])?.hasUnseenBell == true)
        list.activate(ids[1])
        #expect(!list.hasBackgroundBadge)
    }

    @Test func theActiveSessionCollectsBadgesWhileTheHomeScreenIsShown() {
        var (list, ids) = three()
        list.setActiveVisible(false)
        list.noteOutput(ids[2], at: t0)
        #expect(list.entry(ids[2])?.hasUnseenOutput == true)
        #expect(list.hasBackgroundBadge)
        list.setActiveVisible(true)
        #expect(list.entry(ids[2])?.hasBadge == false)
    }

    @Test func inputUpdatesActivityWithoutABadge() {
        var (list, ids) = three()
        list.noteInput(ids[0], at: t0 + .seconds(5))
        #expect(list.entry(ids[0])?.lastActivity == t0 + .seconds(5))
        #expect(list.entry(ids[0])?.hasBadge == false)
    }

    @Test func reconnectOrderStartsWithTheActiveSession() {
        var (list, ids) = three()
        #expect(list.reconnectOrder == [ids[2], ids[0], ids[1]])
        list.activate(ids[1])
        #expect(list.reconnectOrder == [ids[1], ids[0], ids[2]])
        #expect(SessionList().reconnectOrder.isEmpty)
    }

    @Test func relativeTimes() {
        #expect(SessionList.relativeTime(since: nil, now: t0) == "no activity")
        #expect(SessionList.relativeTime(since: t0, now: t0 + .seconds(2)) == "now")
        #expect(SessionList.relativeTime(since: t0, now: t0 + .seconds(42)) == "42 s ago")
        #expect(SessionList.relativeTime(since: t0, now: t0 + .seconds(600)) == "10 min ago")
        #expect(SessionList.relativeTime(since: t0, now: t0 + .seconds(7300)) == "2 h ago")
        #expect(SessionList.relativeTime(since: t0, now: t0 + .seconds(200_000)) == "2 d ago")
        #expect(SessionList.relativeTime(since: t0 + .seconds(5), now: t0) == "now", "clock oddities")
    }

    @Test func positionLabel() {
        let (list, ids) = three()
        #expect(list.positionLabel(ids[1]) == "2/3 · Pi")
        #expect(list.positionLabel(ids[2]) == "3/3 · Dev box · agents")
    }
}
