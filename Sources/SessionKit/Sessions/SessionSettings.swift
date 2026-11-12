import MoshammerConfig
import TerminalCore

/// The parts of the config one session works with: its profile and what the profile refers
/// to, resolved against a `Configuration`. A reference the config cannot satisfy (possible
/// only in a file that slipped past validation) falls back to the built-in preset.
public struct SessionProfile: Equatable, Sendable {
    public var profile: Profile
    public var keyBar: KeyBar
    public var gestureMap: GestureMap
    public var theme: Theme
    /// The terminal's ⋯ menu: the profile's, or the default one (`Configuration.menu(for:)`).
    public var menu: TerminalMenu
    /// `[zellij_actions]`, to resolve `{ zellij = "…" }` actions of the key bar and gestures.
    public var zellijActions: [String: Action]
    /// `app.link_open_mode`: how a tapped link opens.
    public var linkOpenMode: LinkOpenMode

    public var scroll: ScrollSettings { profile.scroll }

    public init(profile: Profile, configuration: Configuration) {
        self.profile = profile
        keyBar = configuration.keyBar(id: profile.keyBar) ?? Presets.claudeZellijKeyBar
        gestureMap = configuration.gestureMap(id: profile.gestures) ?? Presets.defaultGestureMap
        theme = configuration.theme(id: profile.theme) ?? Presets.dracula
        menu = configuration.menu(for: profile)
        zellijActions = configuration.zellijActions
        linkOpenMode = configuration.app.linkOpenMode
    }

    /// Key bar, gestures, scrolling and the paste rule as runtime types.
    public var inputPlan: SessionInputPlan {
        SessionInputPlan(
            profile: profile, keyBar: keyBar, gestureMap: gestureMap, menu: menu, zellijActions: zellijActions)
    }
}

/// One thing an open session must take over after the config changed.
public enum SessionSettingsUpdate: String, Hashable, Sendable, CaseIterable {
    /// The key bar's pages, buttons, symbols or what its keys send: rebuild it in place.
    case keyBar
    /// The gesture map (what swipes, taps and the long press run).
    case gestures
    /// The terminal's ⋯ menu: its items, what its entries send, or where its button is
    /// (also when a key or gesture that opens a hidden menu came or went).
    case menu
    /// Scroll mode, step size, acceleration or scroll keys.
    case scroll
    /// `paste_confirm_multiline`.
    case pasteConfirmation
    /// `[profiles.voice]`: language, mode, activation. Read when a dictation starts.
    case voice
    /// `clipboard_osc52`, for the next request; a waiting one is resolved by it.
    case clipboardPolicy
    /// `app.link_open_mode`.
    case linkOpenMode
    /// The theme: colours, font, size.
    case theme
    /// `mosh.prediction`: applied to the running Mosh connection at once.
    case moshPrediction
    /// Host, port, user, key, startup command or Mosh options. Nothing reconnects; the next
    /// connection attempt of the session uses them.
    case connection
    /// The profile's display name.
    case name
}

/// What an open session does when the config was saved in the app or reloaded after a hand
/// edit (ADR 0013, change of 2026-11-11): the settings it uses from now on, and the list of
/// things that actually changed for it. Pure; `SessionModel` and the terminal's view
/// controller apply it.
///
/// - **The profile is still there** (same id): everything is resolved again. An update is
///   listed only when the *result* differs, so saving an unrelated host, or a key bar this
///   session does not use, lists nothing and touches nothing.
/// - **The profile is gone** (deleted, or its id was changed): the session is a live
///   connection and keeps running with the settings it has; `profileMissing` is set and
///   there are no updates. It comes back by itself when a profile with that id reappears.
/// - Connection fields never reconnect a session (`connection`); see
///   `ProfileConnectionPlan.refreshed`.
public struct SessionSettingsRefresh: Sendable {
    /// The settings the session uses from now on (unchanged when the profile is missing).
    public var settings: SessionProfile
    /// `settings` as runtime types.
    public var input: SessionInputPlan
    public var updates: Set<SessionSettingsUpdate>
    /// The session's profile is not in the config (any more).
    public var profileMissing: Bool
    /// The profile's scroll *mode* changed (not merely a step size): the session's scroll
    /// mode follows the profile again, also when another one was picked in the ⋯ menu.
    public var scrollModeChanged: Bool
    /// Sticky modifiers that still have a key (on the key bar, or as a gesture). The others
    /// are turned off; these keep their state (armed or locked).
    public var stickyModifiers: Set<StickyModifierKey>
    /// The toast for settings that could not be used, when the refresh brought new ones
    /// (the same sentence a session shows when it is opened with them).
    public var issueSummary: String?

    public init(current: SessionProfile, configuration: Configuration) {
        let oldInput = current.inputPlan
        guard let profile = configuration.profile(id: current.profile.id) else {
            settings = current
            input = oldInput
            updates = []
            profileMissing = true
            scrollModeChanged = false
            stickyModifiers = oldInput.stickyModifiers
            issueSummary = nil
            return
        }
        let new = SessionProfile(profile: profile, configuration: configuration)
        let newInput = new.inputPlan

        var updates: Set<SessionSettingsUpdate> = []
        // Compared as the session uses them: a renamed Zellij action or an edited one that
        // no button refers to changes nothing here.
        if newInput.keyBar != oldInput.keyBar { updates.insert(.keyBar) }
        if newInput.gestures != oldInput.gestures { updates.insert(.gestures) }
        if newInput.menu != oldInput.menu || newInput.menuButton != oldInput.menuButton { updates.insert(.menu) }
        if newInput.scroll != oldInput.scroll || newInput.keyScrollMode != oldInput.keyScrollMode {
            updates.insert(.scroll)
        }
        if newInput.confirmMultilinePaste != oldInput.confirmMultilinePaste { updates.insert(.pasteConfirmation) }
        if new.profile.voice != current.profile.voice { updates.insert(.voice) }
        if new.profile.clipboardOSC52 != current.profile.clipboardOSC52 { updates.insert(.clipboardPolicy) }
        if new.linkOpenMode != current.linkOpenMode { updates.insert(.linkOpenMode) }
        if new.theme != current.theme { updates.insert(.theme) }
        // `mosh.prediction` is not a connection setting: the running connection follows it.
        var (newMosh, oldMosh) = (new.profile.mosh, current.profile.mosh)
        newMosh.prediction = .adaptive
        oldMosh.prediction = .adaptive
        if ProfileConnectionPlan(profile: new.profile) != ProfileConnectionPlan(profile: current.profile)
            || newMosh != oldMosh
        {
            updates.insert(.connection)
        }
        if new.profile.name != current.profile.name { updates.insert(.name) }
        if new.profile.moshPrediction != current.profile.moshPrediction { updates.insert(.moshPrediction) }

        settings = new
        input = newInput
        self.updates = updates
        profileMissing = false
        scrollModeChanged = new.profile.scroll.mode != current.profile.scroll.mode
        stickyModifiers = newInput.stickyModifiers
        issueSummary = newInput.issues != oldInput.issues ? newInput.issueSummary : nil
    }
}

extension SessionInputPlan {
    /// The sticky modifiers that have a key: a `{ modifier = … }` button on any page of the
    /// key bar, or a gesture mapped to one.
    public var stickyModifiers: Set<StickyModifierKey> {
        var keys = Set(keyBar.pages.flatMap(\.items).compactMap(\.modifier))
        for action in gestures.values {
            if case .modifier(let key) = action { keys.insert(key) }
        }
        return keys
    }
}

extension ProfileConnectionPlan {
    /// The plan an **open** session connects with after its profile was edited: host, port,
    /// user, key and startup command are the profile's new ones and apply to the session's
    /// next connection attempt (a reconnect, Retry, Reopen). Two things stay:
    ///
    /// - the **transport kind** (SSH or Mosh). How a session reconnects, resumes and is
    ///   restored was decided when it was opened; a host switched from SSH to Mosh (or
    ///   back) applies to sessions opened from then on.
    /// - a startup command of this session only (a Zellij session chosen in the picker).
    public func refreshed(from profile: Profile, startupOverride: String?) -> ProfileConnectionPlan {
        var plan = ProfileConnectionPlan(profile: profile)
        plan.transport = transport
        if let startupOverride { plan = plan.withStartupCommand(startupOverride) }
        return plan
    }
}
