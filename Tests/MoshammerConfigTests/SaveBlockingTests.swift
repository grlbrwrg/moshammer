import Testing
@testable import MoshammerConfig

/// Saving one host: what in the rest of the file may block it.
@Suite struct SaveBlockingTests {
    let keys: Set<String> = ["k-ok"]

    /// Two hosts; `broken` names a key that is not in the key store (deleted on this
    /// iPhone, or a config from another one).
    var start: Configuration {
        var c = Presets.defaultConfiguration
        c.profiles = [
            Profile(id: "broken", name: "Broken", host: "a.example", user: "me", sshKey: "k-gone"),
            Profile(id: "fine", name: "Fine", host: "b.example", user: "me", sshKey: "k-ok"),
        ]
        return c
    }

    @Test func anotherHostsMissingKeyDoesNotBlock() {
        var new = start
        new.profiles[1].name = "Fine, renamed"
        #expect(start.errorsBlocking(new, editedPath: "profiles[1]", knownKeyIDs: keys).isEmpty)
        // The problem is still reported as such.
        #expect(new.validate(knownKeyIDs: keys).map(\.path) == ["profiles[0].ssh_key"])
    }

    @Test func aNewHostIsNotBlockedEither() {
        var new = start
        new.profiles.append(Profile(id: "third", name: "Third", host: "c.example", user: "me", sshKey: nil))
        #expect(start.errorsBlocking(new, editedPath: "profiles[2]", knownKeyIDs: keys).isEmpty)
    }

    @Test func theEditedHostsOwnMissingKeyStillBlocks() {
        var new = start
        new.profiles[0].name = "Broken, renamed"
        #expect(start.errorsBlocking(new, editedPath: "profiles[0]", knownKeyIDs: keys).map(\.path) == ["profiles[0].ssh_key"])
        new.profiles[0].sshKey = "k-ok"
        #expect(start.errorsBlocking(new, editedPath: "profiles[0]", knownKeyIDs: keys).isEmpty)
    }

    @Test func aProblemTheEditCausesElsewhereBlocks() {
        var new = start
        // Taking the other host's id makes both entries duplicates.
        new.profiles[1].id = "broken"
        let paths = start.errorsBlocking(new, editedPath: "profiles[1]", knownKeyIDs: keys).map(\.path)
        #expect(paths.contains("profiles[1].id"))
    }

    @Test func profilesTenAndOneAreDifferentHosts() {
        var c = Presets.defaultConfiguration
        c.profiles = (0...10).map { i in
            Profile(id: "h\(i)", name: "H\(i)", host: "h.example", user: "me", sshKey: i == 10 ? "k-gone" : nil)
        }
        var new = c
        new.profiles[1].name = "renamed"
        #expect(c.errorsBlocking(new, editedPath: "profiles[1]", knownKeyIDs: keys).isEmpty)
    }
}
