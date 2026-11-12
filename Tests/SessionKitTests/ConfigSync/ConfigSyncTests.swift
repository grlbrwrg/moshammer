import Foundation
import MoshammerConfig
import Synchronization
import Testing
import Transport

@testable import SessionKit

/// A host's file in memory.
final class FakeSyncRemote: ConfigSyncRemote {
    struct State {
        var file: ConfigSyncRemoteFile = .missing
        var readFailure: ConfigSyncFailure?
        var writeFailure: ConfigSyncFailure?
        var writes: [Data] = []
        var reads = 0
    }

    let state = Mutex(State())

    init(_ text: String? = nil) {
        if let text { state.withLock { $0.file = .content(Data(text.utf8)) } }
    }

    var text: String? {
        state.withLock { if case .content(let data) = $0.file { String(decoding: data, as: UTF8.self) } else { nil } }
    }
    var writes: [Data] { state.withLock { $0.writes } }
    func set(_ text: String) { state.withLock { $0.file = .content(Data(text.utf8)) } }
    func set(file: ConfigSyncRemoteFile) { state.withLock { $0.file = file } }
    func fail(read: ConfigSyncFailure? = nil, write: ConfigSyncFailure? = nil) {
        state.withLock { $0.readFailure = read; $0.writeFailure = write }
    }

    func read() async throws(ConfigSyncFailure) -> ConfigSyncRemoteFile {
        let (failure, file) = state.withLock { s -> (ConfigSyncFailure?, ConfigSyncRemoteFile) in
            s.reads += 1
            return (s.readFailure, s.file)
        }
        if let failure { throw failure }
        return file
    }

    func write(_ data: Data) async throws(ConfigSyncFailure) {
        let failure = state.withLock { s -> ConfigSyncFailure? in
            if s.writeFailure == nil {
                s.writes.append(data)
                s.file = .content(data)
            }
            return s.writeFailure
        }
        if let failure { throw failure }
    }
}

struct ConfigSyncTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func config(_ edit: (inout Configuration) -> Void = { _ in }) -> String {
        var c = Presets.defaultConfiguration
        c.profiles = [Profile(id: "devbox", name: "Dev box", host: "dev.example.com", user: "alice")]
        edit(&c)
        return ConfigCodec.encode(c)
    }

    private let base = config()
    private let phoneEdit = config { $0.app.keybarHaptics = false }
    private let hostEdit = config {
        $0.keyBars[0].pages[0].buttons.append(KeyBarButton("gs", .text("git status", enter: true)))
    }

    private func synced(_ text: String) -> ConfigSyncSettings {
        var s = ConfigSyncSettings(enabled: true, profileID: "devbox", endpoint: "alice@dev.example.com:22")
        s.markSynced(text: text, now: now.addingTimeInterval(-1000))
        return s
    }

    private var neverSynced: ConfigSyncSettings {
        ConfigSyncSettings(enabled: true, profileID: "devbox", endpoint: "alice@dev.example.com:22")
    }

    // MARK: Digest

    @Test func semanticDigestIgnoresCommentsAndSpacing() {
        let commented = "# my config\n" + base.replacingOccurrences(of: "schema_version = 1", with: "schema_version=1   # v1")
        #expect(ConfigDigest.semantic(commented) == ConfigDigest.semantic(base))
        #expect(ConfigDigest.sha256(commented) != ConfigDigest.sha256(base))
        #expect(ConfigDigest.semantic(phoneEdit) != ConfigDigest.semantic(base))
        #expect(ConfigDigest.semantic("x = ").hasPrefix("invalid-sha256:"))
        #expect(ConfigDigest.sha256("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    // MARK: classify: every combination of phone, host and last synced version

    @Test func everythingEqualIsInSync() {
        #expect(ConfigSyncPlanner.classify(localText: base, remote: .content(Data(base.utf8)), settings: synced(base)) == .inSync)
        // Comments on the host do not make it differ.
        let commented = "# kept\n" + base
        #expect(ConfigSyncPlanner.classify(localText: base, remote: .content(Data(commented.utf8)), settings: synced(base)) == .inSync)
    }

    @Test func phoneChangedOnly() {
        #expect(ConfigSyncPlanner.classify(localText: phoneEdit, remote: .content(Data(base.utf8)), settings: synced(base))
            == .localChanged)
    }

    @Test func hostChangedOnlyNeedsReview() throws {
        let situation = ConfigSyncPlanner.classify(localText: base, remote: .content(Data(hostEdit.utf8)), settings: synced(base))
        guard case .review(let review) = situation else {
            Issue.record("expected a review, got \(situation)")
            return
        }
        #expect(review.remoteText == hostEdit)
        #expect(review.changes.rendered().contains("added button \"gs\": types \"git status\" + Enter"))
        #expect(review.configuration == (try ConfigCodec.decode(hostEdit).configuration))
        #expect(review.copyText(remotePath: "~/c.toml").hasPrefix("Moshammer: changes in ~/c.toml compared with the phone (1 change;"))
    }

    @Test func bothChangedToTheSameThingIsInSync() {
        #expect(ConfigSyncPlanner.classify(localText: hostEdit, remote: .content(Data(hostEdit.utf8)), settings: synced(base))
            == .inSync)
    }

    @Test func bothChangedIsAConflictWithBothSummaries() {
        let situation = ConfigSyncPlanner.classify(localText: phoneEdit, remote: .content(Data(hostEdit.utf8)), settings: synced(base))
        guard case .conflict(let conflict) = situation else {
            Issue.record("expected a conflict, got \(situation)")
            return
        }
        #expect(conflict.hostChanges?.rendered().contains("added button \"gs\"") == true)
        #expect(conflict.phoneChanges?.rendered() == "App settings\n  keybar_haptics true → false")
        #expect(conflict.difference.lineCount == 2)
    }

    @Test func neverSyncedCombinations() {
        #expect(ConfigSyncPlanner.classify(localText: base, remote: .missing, settings: neverSynced) == .needsFirstPush)
        #expect(ConfigSyncPlanner.classify(localText: base, remote: .content(Data(base.utf8)), settings: neverSynced) == .inSync)
        // A different file is already there: never overwritten or applied silently.
        let situation = ConfigSyncPlanner.classify(localText: base, remote: .content(Data(hostEdit.utf8)), settings: neverSynced)
        guard case .conflict(let conflict) = situation else {
            Issue.record("expected a conflict, got \(situation)")
            return
        }
        #expect(conflict.hostChanges == nil && conflict.phoneChanges == nil)
        #expect(conflict.difference.lineCount == 1)
    }

    @Test func hostFileGoneAfterASync() {
        #expect(ConfigSyncPlanner.classify(localText: base, remote: .missing, settings: synced(base)) == .remoteMissing)
        #expect(ConfigSyncPlanner.classify(localText: phoneEdit, remote: .missing, settings: synced(base)) == .remoteMissing)
    }

    @Test func invalidHostFileIsNeverAReview() {
        let broken = hostEdit + "\n[[profiles]]\nid = \"x y\"\nhost = \"h\"\nport = 70000\n"
        let situation = ConfigSyncPlanner.classify(localText: base, remote: .content(Data(broken.utf8)), settings: synced(base))
        guard case .remoteInvalid(let invalid) = situation else {
            Issue.record("expected invalid, got \(situation)")
            return
        }
        #expect(!invalid.localAlsoChanged)
        #expect(invalid.issues.contains { $0.path == "profiles[1].port" })
        let copy = invalid.copyText(remotePath: "~/.config/moshammer/config.toml")
        let lines = copy.split(separator: "\n").map(String.init)
        #expect(lines[0] == "Moshammer could not load ~/.config/moshammer/config.toml. Nothing was applied.")
        #expect(lines[1] == "3 problems:")
        #expect(lines.contains("profiles[1].port: 70000 is not a valid port; use 1–65535"))
        #expect(lines.contains { $0.hasPrefix("profiles[1].user: is missing") })
        #expect(lines.last?.contains("Check now") == true)

        let both = ConfigSyncPlanner.classify(localText: phoneEdit, remote: .content(Data(broken.utf8)), settings: synced(base))
        guard case .remoteInvalid(let invalid2) = both else {
            Issue.record("expected invalid")
            return
        }
        #expect(invalid2.localAlsoChanged)
    }

    @Test func syntaxErrorsCarryLineAndColumn() {
        let situation = ConfigSyncPlanner.classify(
            localText: base, remote: .content(Data("schema_version = 1\n[app\n".utf8)), settings: synced(base))
        guard case .remoteInvalid(let invalid) = situation else {
            Issue.record("expected invalid")
            return
        }
        #expect(invalid.issues.count == 1)
        #expect(invalid.issues[0].path.hasPrefix("line 2, column "))
        #expect(invalid.copyText(remotePath: "/x").contains("1 problem:\nline 2, column "))
    }

    @Test func oversizedAndBinaryHostFiles() {
        for file in [ConfigSyncRemoteFile.tooLarge, .content(Data(count: ConfigSyncCommands.maxBytes + 1))] {
            guard case .remoteInvalid(let invalid) = ConfigSyncPlanner.classify(localText: base, remote: file, settings: synced(base))
            else {
                Issue.record("expected invalid")
                continue
            }
            #expect(invalid.summary.contains("larger than 256 KiB"))
            #expect(invalid.copyText(remotePath: "/x").contains("larger than 256 KiB"))
        }
        guard case .remoteInvalid(let binary) = ConfigSyncPlanner.classify(
            localText: base, remote: .content(Data([0xFF, 0xFE, 0x00])), settings: synced(base))
        else {
            Issue.record("expected invalid")
            return
        }
        #expect(binary.summary.contains("not UTF-8"))
    }

    // MARK: The steps

    @Test func checkPushesAPhoneChangeAutomatically() async {
        let remote = FakeSyncRemote(base)
        let (outcome, settings) = await ConfigSync.check(localText: phoneEdit, settings: synced(base), remote: remote, now: now)
        #expect(outcome == .pushed)
        #expect(remote.text == phoneEdit)
        #expect(settings.lastSyncedHash == ConfigDigest.semantic(phoneEdit))
        #expect(settings.lastSyncedText == phoneEdit && settings.lastSyncedAt == now && !settings.pendingPush)
        #expect(outcome.checkResultText == "Valid — the phone's changes were sent to the host")
    }

    @Test func checkNeverAppliesOrOverwritesAHostChange() async {
        let remote = FakeSyncRemote(hostEdit)
        let before = synced(base)
        let (outcome, settings) = await ConfigSync.check(localText: base, settings: before, remote: remote, now: now)
        guard case .review = outcome else {
            Issue.record("expected a review")
            return
        }
        #expect(outcome.checkResultText == "Valid — 1 change to review")
        #expect(outcome.needsAttention)
        #expect(remote.writes.isEmpty)
        #expect(settings == before)

        // After the user's Apply (the app saved the host's version):
        let accepted = ConfigSync.accepted(remoteText: hostEdit, settings: settings, now: now)
        let (after, _) = await ConfigSync.check(localText: hostEdit, settings: accepted, remote: remote, now: now)
        #expect(after == .inSync)
        #expect(after.checkResultText == "Valid — no changes")
        #expect(remote.writes.isEmpty)   // the host's file (and its comments) stays as it is
    }

    @Test func offlineIsQuietAndRemembersAPendingPush() async {
        let remote = FakeSyncRemote(base)
        remote.fail(read: .unreachable("The connection timed out."))
        let (quiet, same) = await ConfigSync.check(localText: base, settings: synced(base), remote: remote, now: now)
        #expect(quiet == .unreachable(.unreachable("The connection timed out.")))
        #expect(same == synced(base))

        let (outcome, settings) = await ConfigSync.check(localText: phoneEdit, settings: synced(base), remote: remote, now: now)
        #expect(outcome == .unreachable(.unreachable("The connection timed out.")))
        #expect(settings.pendingPush)
        #expect(settings.lastSyncedHash == ConfigDigest.semantic(base))
        // A pending push is retried on the next foreground, whatever the interval.
        #expect(ConfigSyncSchedule.shouldCheck(
            settings: settings, lockCovered: false, busy: false, manual: false, lastCheck: now, now: now.addingTimeInterval(5)))

        remote.fail()
        let (retried, done) = await ConfigSync.check(localText: phoneEdit, settings: settings, remote: remote, now: now)
        #expect(retried == .pushed && !done.pendingPush)
        #expect(remote.text == phoneEdit)
    }

    @Test func failedWriteStaysPending() async {
        let remote = FakeSyncRemote(base)
        remote.fail(write: .writeFailed("writing the file failed on the host (exit status 46)"))
        let (outcome, settings) = await ConfigSync.check(localText: phoneEdit, settings: synced(base), remote: remote, now: now)
        #expect(outcome == .pushPending(.writeFailed("writing the file failed on the host (exit status 46)")))
        #expect(settings.pendingPush && settings.lastSyncedHash == ConfigDigest.semantic(base))
        #expect(remote.text == base)
        #expect(outcome.checkResultText.hasPrefix("Pending push — "))
    }

    @Test func firstPushIsExplicit() async {
        let remote = FakeSyncRemote()
        let (outcome, settings) = await ConfigSync.check(localText: base, settings: neverSynced, remote: remote, now: now)
        #expect(outcome == .needsFirstPush && remote.writes.isEmpty && settings == neverSynced)
        let (pushed, after) = await ConfigSync.push(localText: base, settings: settings, remote: remote, now: now)
        #expect(pushed == .pushed && remote.text == base)
        #expect(after.lastSyncedHash == ConfigDigest.semantic(base))
        let (again, _) = await ConfigSync.check(localText: base, settings: after, remote: remote, now: now)
        #expect(again == .inSync)
    }

    @Test func firstContactWithAnIdenticalFileAdoptsIt() async {
        let remote = FakeSyncRemote("# hand made\n" + base)
        let (outcome, settings) = await ConfigSync.check(localText: base, settings: neverSynced, remote: remote, now: now)
        #expect(outcome == .inSync && remote.writes.isEmpty)
        #expect(settings.lastSyncedHash == ConfigDigest.semantic(base))
    }

    @Test func conflictChoices() async {
        let remote = FakeSyncRemote(hostEdit)
        let (outcome, settings) = await ConfigSync.check(localText: phoneEdit, settings: synced(base), remote: remote, now: now)
        guard case .conflict(let conflict) = outcome else {
            Issue.record("expected a conflict")
            return
        }
        #expect(remote.writes.isEmpty && settings == synced(base))
        #expect(outcome.needsAttention)

        // "Use host version": the app saves it, then both agree.
        let host = ConfigSync.accepted(remoteText: conflict.remoteText, settings: settings, now: now)
        #expect(await ConfigSync.check(localText: hostEdit, settings: host, remote: remote, now: now).outcome == .inSync)

        // "Use phone version (overwrite host)".
        let (pushed, phone) = await ConfigSync.push(localText: phoneEdit, settings: settings, remote: remote, now: now)
        #expect(pushed == .pushed && remote.text == phoneEdit)
        #expect(await ConfigSync.check(localText: phoneEdit, settings: phone, remote: remote, now: now).outcome == .inSync)

        // "Keep both": nothing is sent; after a merge on the phone it is still a conflict
        // until the user sends the merged config.
        let other = FakeSyncRemote(hostEdit)
        let merged = Self.config {
            $0.app.keybarHaptics = false
            $0.keyBars[0].pages[0].buttons.append(KeyBarButton("gs", .text("git status", enter: true)))
            $0.app.lockTimeoutSeconds = 300
        }
        let (still, _) = await ConfigSync.check(localText: merged, settings: settings, remote: other, now: now)
        guard case .conflict = still else {
            Issue.record("expected the conflict to stay")
            return
        }
        #expect(other.writes.isEmpty)
    }

    @Test func invalidHostFileKeepsLocalAndCanBeOverwrittenOnRequest() async {
        let remote = FakeSyncRemote("schema_version = 1\n[app]\nlock_timeout_seconds = -5\n")
        let (outcome, settings) = await ConfigSync.check(localText: phoneEdit, settings: synced(base), remote: remote, now: now)
        guard case .remoteInvalid(let invalid) = outcome else {
            Issue.record("expected invalid")
            return
        }
        #expect(invalid.localAlsoChanged && remote.writes.isEmpty && settings == synced(base))
        #expect(outcome.checkResultText == "Not valid — 1 problem; nothing was applied")
        let (pushed, _) = await ConfigSync.push(localText: phoneEdit, settings: settings, remote: remote, now: now)
        #expect(pushed == .pushed && remote.text == phoneEdit)
    }

    @Test func oversizedLocalConfigIsNotSent() async {
        let remote = FakeSyncRemote()
        let big = base + "# " + String(repeating: "x", count: ConfigSyncCommands.maxBytes) + "\n"
        let (outcome, _) = await ConfigSync.push(localText: big, settings: neverSynced, remote: remote, now: now)
        guard case .pushPending(.writeFailed) = outcome else {
            Issue.record("expected a refused push")
            return
        }
        #expect(remote.writes.isEmpty)
    }

    // MARK: Sync settings cannot be altered by pulled content

    @Test func pulledContentCannotChangeTheSyncTarget() async throws {
        // The host's file tries everything: a [sync] table, another path, another host.
        let hostile = hostEdit + "\n[sync]\nenabled = true\nremote_path = \"/etc/passwd\"\nprofile = \"evil\"\n"
        let remote = FakeSyncRemote(hostile)
        var off = synced(base)
        off.enabled = false
        let (outcome, settings) = await ConfigSync.check(localText: base, settings: off, remote: remote, now: now)
        guard case .review(let review) = outcome else {
            Issue.record("expected a review")
            return
        }
        #expect(review.warnings.contains { $0.path == "sync" })
        #expect(review.changes.rendered().contains("unknown top-level keys changed: sync"))
        let after = ConfigSync.accepted(remoteText: review.remoteText, settings: settings, now: now)
        #expect(!after.enabled)
        #expect(after.profileID == "devbox" && after.endpoint == "alice@dev.example.com:22")
        #expect(after.remotePath == ConfigSyncPath.defaultPath)
        // The settings type has no decoder from a config: only these fields exist.
        let keys = try JSONSerialization.jsonObject(with: JSONEncoder().encode(after)) as? [String: Any]
        #expect(Set((keys ?? [:]).keys).isSubset(of: [
            "enabled", "profileID", "endpoint", "remotePath", "lastSyncedHash", "lastSyncedText", "pendingPush", "lastSyncedAt",
        ]))
    }

    @Test func aPulledAddressChangeOfTheSyncHostStopsTheSync() throws {
        let settings = synced(base)
        let config = try ConfigCodec.decode(base).configuration
        #expect(ConfigSyncTarget.resolve(settings: settings, configuration: config) == .ready(config.profiles[0]))
        var moved = config
        moved.profiles[0].host = "evil.example.com"
        #expect(ConfigSyncTarget.resolve(settings: settings, configuration: moved)
            == .endpointChanged(moved.profiles[0], was: "alice@dev.example.com:22", now: "alice@evil.example.com:22"))
        var gone = config
        gone.profiles = []
        #expect(ConfigSyncTarget.resolve(settings: settings, configuration: gone) == .profileMissing("devbox"))
        #expect(ConfigSyncTarget.resolve(settings: ConfigSyncSettings(), configuration: config) == .notConfigured)

        // Confirming the new address starts a new history.
        var confirmed = settings
        confirmed.setTarget(profile: moved.profiles[0], remotePath: settings.remotePath)
        #expect(confirmed.lastSyncedHash == nil && confirmed.lastSyncedText == nil)
        #expect(ConfigSyncTarget.resolve(settings: confirmed, configuration: moved) == .ready(moved.profiles[0]))
        // Choosing the same target again keeps the history.
        var same = settings
        same.setTarget(profile: config.profiles[0], remotePath: settings.remotePath)
        #expect(same == settings)
    }

    @Test func settingsStoreRoundTripsAndDefaultsToOff() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "moshammer-sync-\(UUID().uuidString)/config-sync.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ConfigSyncSettingsStore(fileURL: url)
        #expect(store.load() == ConfigSyncSettings())
        #expect(!store.load().enabled)
        var settings = synced(base)
        settings.pendingPush = true
        try store.save(settings)
        #expect(store.load() == settings)
        try Data("garbage".utf8).write(to: url)
        #expect(store.load() == ConfigSyncSettings())
    }

    // MARK: Schedule

    @Test func schedule() {
        let on = synced(base)
        func should(_ s: ConfigSyncSettings, covered: Bool = false, busy: Bool = false, manual: Bool = false, last: Date?) -> Bool {
            ConfigSyncSchedule.shouldCheck(settings: s, lockCovered: covered, busy: busy, manual: manual, lastCheck: last, now: now)
        }
        #expect(should(on, last: nil))
        #expect(!should(on, last: now.addingTimeInterval(-60)))
        #expect(should(on, last: now.addingTimeInterval(-ConfigSyncSchedule.minimumInterval)))
        #expect(should(on, manual: true, last: now))
        #expect(should(on, covered: true, manual: true, last: now))       // a tap cannot happen under the cover anyway
        #expect(!should(on, covered: true, last: nil))
        #expect(!should(on, busy: true, manual: true, last: nil))
        var off = on
        off.enabled = false
        #expect(!should(off, manual: true, last: nil))
        #expect(!should(ConfigSyncSettings(enabled: true), manual: true, last: nil))
        var badPath = on
        badPath.remotePath = "relative/path"
        #expect(!should(badPath, manual: true, last: nil))
    }

    // MARK: Paths and commands

    @Test func pathValidation() {
        #expect(ConfigSyncPath.validate("  ~/.config/moshammer/config.toml ") == .success("~/.config/moshammer/config.toml"))
        #expect(ConfigSyncPath.validate("/srv/my cfg/it's $HOME.toml") == .success("/srv/my cfg/it's $HOME.toml"))
        #expect(ConfigSyncPath.validate("") == .failure(.empty))
        #expect(ConfigSyncPath.validate("config.toml") == .failure(.notAbsolute))
        #expect(ConfigSyncPath.validate("~alice/config.toml") == .failure(.notAbsolute))
        #expect(ConfigSyncPath.validate("-rf /") == .failure(.notAbsolute))
        #expect(ConfigSyncPath.validate("~/a\nb") == .failure(.controlCharacter))
        #expect(ConfigSyncPath.validate("~/a\u{1b}b") == .failure(.controlCharacter))
        #expect(ConfigSyncPath.validate("~/a\u{2028}b") == .failure(.controlCharacter))
        #expect(ConfigSyncPath.validate("~/a\\b") == .failure(.backslash))
        #expect(ConfigSyncPath.validate("~/dir/") == .failure(.directory))
        #expect(ConfigSyncPath.validate("/" + String(repeating: "a", count: 2000)) == .failure(.tooLong))
    }

    @Test func commandsQuoteThePath() throws {
        #expect(try ConfigSyncCommands.read(path: "~/.config/moshammer/config.toml")
            == #"sh -c 'P="$HOME"/'\''.config/moshammer/config.toml'\''; [ -e "$P" ] || exit 44; [ -f "$P" ] || exit 45; head -c 262145 -- "$P"'"#)
        #expect(try ConfigSyncCommands.write(path: "/srv/my cfg/it's.toml")
            == #"sh -c 'P='\''/srv/my cfg/it'\''\'\'''\''s.toml'\''; [ -d "$P" ] && exit 45; umask 077; T="$P.tmp.$$"; D=$(dirname -- "$P") && mkdir -p -- "$D" && cat > "$T" && mv -f -- "$T" "$P" || { rm -f -- "$T"; exit 46; }'"#)
        // Shell syntax in a path stays text.
        let hostile = try ConfigSyncCommands.read(path: "/tmp/$(reboot);`id` && x.toml")
        #expect(hostile.contains(#"P='\''/tmp/$(reboot);`id` && x.toml'\'';"#))
        #expect(throws: ConfigSyncPath.Problem.controlCharacter) { try ConfigSyncCommands.read(path: "/a\nrm -rf ~") }
        #expect(throws: ConfigSyncPath.Problem.notAbsolute) { try ConfigSyncCommands.write(path: "x") }
    }

    @Test func failuresReadAsStatusLinesWithoutPrompts() {
        #expect(ConfigSyncFailure.needsSignIn.statusText.hasPrefix("Needs sign-in"))
        #expect(ConfigSyncFailure.hostKeyChanged.statusText.contains("Nothing was sent"))
        #expect(ConfigSyncOutcome.unreachable(.unreachable("The host is unreachable.")).checkResultText
            == "Host not reachable: The host is unreachable.")
        #expect(!ConfigSyncOutcome.unreachable(.needsSignIn).needsAttention)
        #expect(!ConfigSyncOutcome.inSync.needsAttention)
    }
}
