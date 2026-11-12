import MoshKit
import MoshammerConfig
import SessionKit
import TerminalCore
import Testing

/// What an open session takes over when the config changes (ADR 0013, change of 2026-11-11).
@Suite struct SessionSettingsRefreshTests {
    private func baseConfig() -> Configuration {
        var config = Presets.defaultConfiguration
        config.keyBars.append(Presets.plainShellKeyBar)
        config.gestureMaps.append(Presets.sessionsOnlyGestureMap)
        config.profiles = [
            Profile(id: "dev", name: "Dev box", host: "dev.example.com", user: "alice", sshKey: "main"),
            Profile(
                id: "pi", name: "Pi", host: "10.0.0.5", user: "pi", startupCommand: "",
                keyBar: Presets.plainShellKeyBar.id, theme: "solarized-light"),
        ]
        return config
    }

    private func session(_ id: String = "dev", in config: Configuration) -> SessionProfile {
        SessionProfile(profile: config.profile(id: id)!, configuration: config)
    }

    private func refresh(_ change: (inout Configuration) -> Void, profile: String = "dev") -> SessionSettingsRefresh {
        let config = baseConfig()
        var changed = config
        change(&changed)
        return SessionSettingsRefresh(current: session(profile, in: config), configuration: changed)
    }

    // MARK: Nothing to do

    @Test func anUnchangedConfigListsNothing() {
        let result = refresh { _ in }
        #expect(result.updates.isEmpty)
        #expect(!result.profileMissing)
        #expect(!result.scrollModeChanged)
        #expect(result.issueSummary == nil)
        #expect(result.settings == session(in: baseConfig()))
    }

    @Test func changesToOtherHostsAndUnusedItemsListNothing() {
        let result = refresh { config in
            config.profiles[1].host = "10.0.0.6"
            config.profiles[1].scroll.mode = .scrollback
            // A key bar, a gesture map and a theme this session does not use.
            config.keyBars[1].pages[0].buttons.removeLast()
            config.gestureMaps[1].actions[.tap] = .paste
            config.themes[2].background = "#000000"
            // Settings that no session reads.
            config.app.lockTimeoutSeconds = 5
            config.app.keybarHaptics = false
        }
        #expect(result.updates.isEmpty)
    }

    @Test func aZellijActionNoButtonOrGestureUsesChangesNothing() {
        let result = refresh { config in
            config.zellijActions["unused"] = .key("x", ctrl: true)
        }
        #expect(result.updates.isEmpty)
        // The session's copy of the table follows all the same.
        #expect(result.settings.zellijActions["unused"] != nil)
    }

    // MARK: Key bar

    @Test func anEditedKeyBarIsRebuilt() {
        let result = refresh { config in
            config.keyBars[0].pages[0].buttons.insert(KeyBarButton("^D", .key("d", ctrl: true)), at: 0)
        }
        #expect(result.updates == [.keyBar])
        #expect(result.input.keyBar.pages[0].items[0].label == "^D")
        #expect(result.input.keyBar.pages[0].items[0].action == .key(KeyEvent("d", modifiers: .control)))
    }

    @Test func movingAButtonALabelOrASymbolIsAKeyBarUpdate() {
        #expect(refresh { $0.keyBars[0].pages[0].buttons.swapAt(0, 1) }.updates == [.keyBar])
        #expect(refresh { $0.keyBars[0].pages[0].buttons[0].label = "ESC" }.updates == [.keyBar])
        #expect(refresh { $0.keyBars[0].pages[0].buttons[0].symbol = "escape" }.updates == [.keyBar])
        #expect(refresh { $0.keyBars[0].pages.removeLast() }.updates == [.keyBar])
        #expect(refresh { $0.keyBars[0].pages[1].name = "More" }.updates == [.keyBar])
    }

    @Test func aRenamedKeyBarIsNotAnUpdate() {
        #expect(refresh { $0.keyBars[0].name = "Mine" }.updates.isEmpty)
    }

    @Test func theProfilePointingAtAnotherKeyBarIsAKeyBarUpdate() {
        let result = refresh { $0.profiles[0].keyBar = Presets.plainShellKeyBar.id }
        #expect(result.updates == [.keyBar])
        #expect(result.settings.keyBar.id == Presets.plainShellKeyBar.id)
    }

    @Test func aZellijActionChangeReachesTheButtonsAndGesturesThatUseIt() {
        // tab_next is on the key bar and on swipe left.
        let result = refresh { $0.zellijActions["tab_next"] = .key("n", alt: true) }
        #expect(result.updates == [.keyBar, .gestures])
        #expect(result.input.gestures[.swipeLeft] == .key(KeyEvent("n", modifiers: .alt)))
        // new_tab is only on the key bar.
        #expect(refresh { $0.zellijActions["new_tab"] = .key("t", alt: true) }.updates == [.keyBar])
    }

    // MARK: Gestures, scrolling, paste

    @Test func anEditedGestureMapIsAGesturesUpdate() {
        let result = refresh { $0.gestureMaps[0].actions[.longPress] = .paste }
        #expect(result.updates == [.gestures])
        #expect(result.input.gestures[.longPress] == .paste)
        #expect(refresh { $0.gestureMaps[0].actions[.swipeLeft] = nil }.updates == [.gestures])
        #expect(refresh { $0.profiles[0].gestures = Presets.sessionsOnlyGestureMap.id }.updates == [.gestures])
    }

    @Test func scrollSettings() {
        let mode = refresh { $0.profiles[0].scroll = ScrollSettings(mode: .scrollback) }
        #expect(mode.updates == [.scroll])
        #expect(mode.scrollModeChanged)
        #expect(mode.input.scroll.mode == .scrollback)

        let step = refresh { $0.profiles[0].scroll.pixelsPerStep = 35 }
        #expect(step.updates == [.scroll])
        #expect(!step.scrollModeChanged, "only the step size: a mode picked in the ⋯ menu stays")
        #expect(step.input.scroll.pointsPerStep == 35)

        let keys = refresh { $0.profiles[0].scroll = ScrollSettings(mode: .keys, up: .key("page_up"), down: .key("page_down")) }
        #expect(keys.updates == [.scroll])
        #expect(keys.scrollModeChanged)
        #expect(keys.input.keyScrollMode != nil)

        // Scroll keys added while the mode stays wheel: the ⋯ menu's "Scroll keys" appears.
        let optional = refresh { config in
            config.profiles[0].scroll.up = .key("up")
            config.profiles[0].scroll.down = .key("down")
        }
        #expect(optional.updates == [.scroll])
        #expect(!optional.scrollModeChanged)
    }

    @Test func pasteConfirmation() {
        let result = refresh { $0.profiles[0].pasteConfirmMultiline = false }
        #expect(result.updates == [.pasteConfirmation])
        #expect(!result.input.confirmMultilinePaste)
    }

    // MARK: Voice, clipboard, links, theme, name

    @Test func voiceClipboardAndLinkSettings() {
        #expect(refresh { $0.profiles[0].voice.language = .de }.updates == [.voice])
        #expect(refresh { $0.profiles[0].voice.mode = .review }.updates == [.voice])
        #expect(refresh { $0.profiles[0].voice.activation = .pushToTalk }.updates == [.voice])
        let clipboard = refresh { $0.profiles[0].clipboardOSC52 = .allow }
        #expect(clipboard.updates == [.clipboardPolicy])
        #expect(clipboard.settings.profile.clipboardOSC52 == .allow)
        let links = refresh { $0.app.linkOpenMode = .system }
        #expect(links.updates == [.linkOpenMode])
        #expect(links.settings.linkOpenMode == .system)
    }

    @Test func themeChanges() {
        #expect(refresh { $0.themes[0].background = "#101010" }.updates == [.theme])
        #expect(refresh { $0.themes[0].fontSize = 15 }.updates == [.theme])
        #expect(refresh { $0.themes[0].selection = "#44475a" }.updates == [.theme])
        let other = refresh { $0.profiles[0].theme = "solarized-dark" }
        #expect(other.updates == [.theme])
        #expect(other.settings.theme.id == "solarized-dark")
    }

    @Test func aRenamedProfile() {
        let result = refresh { $0.profiles[0].name = "Workstation" }
        #expect(result.updates == [.name])
        #expect(result.settings.profile.name == "Workstation")
    }

    // MARK: Connection fields

    @Test func connectionFieldsAreListedButNothingElseIs() {
        #expect(refresh { $0.profiles[0].host = "other.example.com" }.updates == [.connection])
        #expect(refresh { $0.profiles[0].port = 2222 }.updates == [.connection])
        #expect(refresh { $0.profiles[0].user = "root" }.updates == [.connection])
        #expect(refresh { $0.profiles[0].sshKey = nil }.updates == [.connection])
        #expect(refresh { $0.profiles[0].transport = .mosh }.updates == [.connection])
        #expect(refresh { $0.profiles[0].startupCommand = "tmux attach" }.updates == [.connection])
        #expect(refresh { $0.profiles[0].mosh.locale = "de_DE.UTF-8" }.updates == [.connection])
        // Whitespace the connection would trim anyway is not a change.
        #expect(refresh { $0.profiles[0].host = " dev.example.com " }.updates.isEmpty)
    }

    /// `mosh.prediction` is not a connection setting: the running connection follows it.
    @Test func moshPredictionIsItsOwnUpdate() {
        let result = refresh { $0.profiles[0].moshPrediction = .always }
        #expect(result.updates == [.moshPrediction])
        #expect(result.settings.profile.moshPrediction == .always)
        #expect(MoshSessionPolicy.prediction(.adaptive) == .adaptive)
        #expect(MoshSessionPolicy.prediction(.always) == .always)
        #expect(MoshSessionPolicy.prediction(.never) == .never)
    }

    @Test func theNextAttemptUsesTheNewFieldsButKeepsTheTransportKind() {
        let config = baseConfig()
        let plan = ProfileConnectionPlan(profile: config.profiles[0])
        var edited = config.profiles[0]
        edited.host = "new.example.com"
        edited.port = 2200
        edited.user = "admin"
        edited.sshKey = nil
        edited.startupCommand = "tmux attach"
        edited.transport = .mosh
        let next = plan.refreshed(from: edited, startupOverride: nil)
        #expect(next.host == "new.example.com")
        #expect(next.port == 2200)
        #expect(next.user == "admin")
        #expect(next.authentication == .password)
        #expect(next.startupCommand == ProfileConnectionPlan(profile: edited).startupCommand)
        #expect(next.transport == .ssh, "a session keeps the transport it was opened with")
        #expect(next.profileID == "dev")
    }

    @Test func aSessionsOwnStartupCommandSurvivesTheRefresh() {
        let config = baseConfig()
        let plan = ProfileConnectionPlan(profile: config.profiles[0]).withStartupCommand("zellij attach 'work'")
        var edited = config.profiles[0]
        edited.host = "new.example.com"
        edited.startupCommand = "something else"
        let next = plan.refreshed(from: edited, startupOverride: "zellij attach 'work'")
        #expect(next.host == "new.example.com")
        #expect(next.startupCommand == plan.startupCommand)
    }

    // MARK: Several at once

    @Test func everythingThatChangedIsListedOnce() {
        let result = refresh { config in
            config.keyBars[0].pages[0].buttons.removeFirst()
            config.gestureMaps[0].actions[.tap] = .paste
            config.profiles[0].scroll.mode = .scrollback
            config.profiles[0].pasteConfirmMultiline = false
            config.profiles[0].voice.language = .de
            config.profiles[0].clipboardOSC52 = .deny
            config.app.linkOpenMode = .copy
            config.themes[0].foreground = "#ffffff"
            config.profiles[0].host = "x.example.com"
            config.profiles[0].name = "X"
            config.menus[0].items.removeLast()
            config.profiles[0].moshPrediction = .never
        }
        #expect(result.updates == Set(SessionSettingsUpdate.allCases))
    }

    @Test func applyingTheRefreshTwiceIsStable() {
        let config = baseConfig()
        var changed = config
        changed.keyBars[0].pages[0].buttons.removeFirst()
        changed.profiles[0].scroll.mode = .scrollback
        let first = SessionSettingsRefresh(current: session(in: config), configuration: changed)
        #expect(!first.updates.isEmpty)
        let second = SessionSettingsRefresh(current: first.settings, configuration: changed)
        #expect(second.updates.isEmpty)
        #expect(!second.scrollModeChanged)
    }

    // MARK: The profile is gone

    @Test func aDeletedProfileKeepsTheSessionAsItIs() {
        let before = session(in: baseConfig())
        let result = refresh { config in
            config.profiles.removeFirst()
            // Even things the session uses: it keeps what it was opened with.
            config.keyBars[0].pages[0].buttons.removeFirst()
            config.themes[0].background = "#000000"
            config.app.linkOpenMode = .copy
        }
        #expect(result.profileMissing)
        #expect(result.updates.isEmpty)
        #expect(result.settings == before)
        #expect(result.input.keyBar == before.inputPlan.keyBar)
    }

    @Test func aChangedIdCountsAsDeleted() {
        let result = refresh { $0.profiles[0].id = "devbox" }
        #expect(result.profileMissing)
        #expect(result.updates.isEmpty)
    }

    @Test func aProfileThatComesBackIsFollowedAgain() {
        let config = baseConfig()
        var without = config
        without.profiles.removeFirst()
        let gone = SessionSettingsRefresh(current: session(in: config), configuration: without)
        #expect(gone.profileMissing)
        var back = config
        back.profiles[0].name = "Back again"
        let returned = SessionSettingsRefresh(current: gone.settings, configuration: back)
        #expect(!returned.profileMissing)
        #expect(returned.updates == [.name])
    }

    @Test func aDeletedKeyBarFallsBackToThePresetWithoutCrashing() {
        // Cannot be saved by the app (validation refuses it), but a model can be built.
        let result = refresh(
            { config in
                config.keyBars.removeAll { $0.id == Presets.plainShellKeyBar.id }
                config.themes.removeAll { $0.id == "solarized-light" }
            }, profile: "pi")
        #expect(!result.profileMissing)
        #expect(result.updates == [.keyBar, .theme])
        #expect(result.settings.keyBar == Presets.claudeZellijKeyBar)
        #expect(result.settings.theme == Presets.dracula)
    }

    // MARK: Sticky modifiers

    @Test func stickyModifiersThatStillHaveAKeyAreKept() {
        // The preset bar has Ctrl and Alt.
        #expect(refresh { _ in }.stickyModifiers == [.ctrl, .alt])
        let withoutAlt = refresh { config in
            config.keyBars[0].pages[0].buttons.removeAll { $0.action == .modifier(.alt) }
        }
        #expect(withoutAlt.updates == [.keyBar])
        #expect(withoutAlt.stickyModifiers == [.ctrl])
        // A modifier on another page counts.
        let moved = refresh { config in
            config.keyBars[0].pages[0].buttons.removeAll { $0.action == .modifier(.alt) }
            config.keyBars[0].pages[1].buttons.append(KeyBarButton("Alt", .modifier(.alt)))
        }
        #expect(moved.stickyModifiers == [.ctrl, .alt])
        // And one that is a gesture.
        let gesture = refresh { config in
            config.keyBars[0].pages[0].buttons.removeAll { $0.action == .modifier(.alt) }
            config.gestureMaps[0].actions[.twoFingerTap] = .modifier(.alt)
        }
        #expect(gesture.stickyModifiers == [.ctrl, .alt])
        #expect(refresh({ _ in }, profile: "pi").stickyModifiers == SessionProfile(
            profile: baseConfig().profiles[1], configuration: baseConfig()).inputPlan.stickyModifiers)
    }

    // MARK: Settings that cannot be used

    @Test func aButtonThatCannotBeMappedCostsThatButtonAndIsReportedOnce() {
        let config = baseConfig()
        var broken = config
        broken.keyBars[0].pages[0].buttons[0] = KeyBarButton("Esc", .key("escape"))
        let result = SessionSettingsRefresh(current: session(in: config), configuration: broken)
        #expect(result.updates == [.keyBar])
        #expect(result.input.keyBar.pages[0].items.first?.label == "Tab", "the bad button is left out")
        #expect(result.issueSummary?.contains("keybars.claude-zellij.pages[0].buttons[0].action") == true)
        // The same issue again (another save): nothing new to say.
        var again = broken
        again.profiles[0].name = "Renamed"
        let second = SessionSettingsRefresh(current: result.settings, configuration: again)
        #expect(second.updates == [.name])
        #expect(second.issueSummary == nil)
    }

    @Test func aGestureThatCannotBeMappedIsReportedToo() {
        let result = refresh { $0.gestureMaps[0].actions[.tap] = .zellij("no_such_action") }
        #expect(result.input.gestures[.tap] == nil)
        #expect(result.issueSummary?.contains("gesture_maps.default") == true)
    }
}

@Suite struct SessionListRenameTests {
    @Test func renamingASessionChangesItsTitleOnly() {
        var list = SessionList()
        let first = list.add(profileID: "dev", name: "Dev box")
        let second = list.add(profileID: "dev", name: "Dev box", detail: "work")
        list.rename(second, to: "Workstation")
        #expect(list.entry(first)?.title == "Dev box")
        #expect(list.entry(second)?.title == "Workstation · work")
        #expect(list.positionLabel(second) == "2/2 · Workstation · work")
        list.rename(SessionID(rawValue: 99), to: "nobody")
    }
}
