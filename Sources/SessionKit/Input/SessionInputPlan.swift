import MoshammerConfig
import TerminalCore

/// Everything a terminal session needs from the config for input: key bar, gesture actions,
/// scrolling and the paste rule, as runtime types, plus what could not be mapped.
public struct SessionInputPlan: Sendable {
    public var keyBar: KeyBarModel
    public var gestures: [TerminalGesture: TerminalAction]
    /// The profile's scroll mode, step size and acceleration.
    public var scroll: ScrollConfiguration
    /// The profile's `up`/`down` scroll keys, when it has usable ones (for the scroll picker
    /// even while another mode is selected).
    public var keyScrollMode: TerminalScrollMode?
    public var confirmMultilinePaste: Bool
    /// The terminal's ⋯ menu (ADR 0018).
    public var menu: TerminalMenuModel
    /// Settings that were ignored, with config paths. Empty for a validated config.
    public var issues: [ConfigIssue]

    public init(
        profile: Profile, keyBar: KeyBar, gestureMap: GestureMap, menu: TerminalMenu = Presets.defaultMenu,
        zellijActions: [String: Action]
    ) {
        var issues: [ConfigIssue] = []
        self.keyBar = KeyBarModel(
            keyBar: keyBar, zellijActions: zellijActions, path: "keybars.\(keyBar.id)", issues: &issues)
        gestures = ActionMapping.gestureActions(
            for: gestureMap, zellijActions: zellijActions, path: "gesture_maps.\(gestureMap.id)", issues: &issues)
        let scrollPath = "profiles.\(profile.id).scroll"
        scroll = ActionMapping.scrollConfiguration(
            for: profile.scroll, zellijActions: zellijActions, path: scrollPath, issues: &issues)
        if case .keys = scroll.mode {
            keyScrollMode = scroll.mode
        } else {
            // Not the selected mode: optional, so problems with it are not worth reporting.
            var ignored: [ConfigIssue] = []
            keyScrollMode = ActionMapping.keyScrollMode(
                for: profile.scroll, zellijActions: zellijActions, path: scrollPath, issues: &ignored)
        }
        confirmMultilinePaste = profile.pasteConfirmMultiline
        self.menu = TerminalMenuModel(menu: menu, zellijActions: zellijActions, path: "menus.\(menu.id)", issues: &issues)
        self.issues = issues
    }

    /// A key bar button or a gesture opens the menu (`"open_menu"`), so its button may be hidden.
    public var menuOpensWithoutButton: Bool {
        keyBar.pages.flatMap(\.items).contains { $0.action?.opensMenu == true }
            || gestures.values.contains(where: \.opensMenu)
    }

    /// The ⋯ button as it is shown: the menu's, except that a hidden button without any
    /// `open_menu` key or gesture is shown at the top right (`TerminalMenuButton.shown`).
    public var menuButton: TerminalMenuButton {
        menu.button.shown(menuOpensWithoutButton: menuOpensWithoutButton)
    }

    /// One line for a toast when settings were ignored; `nil` when there is nothing to say.
    public var issueSummary: String? {
        guard let first = issues.first else { return nil }
        let more = issues.count > 1 ? " (and \(issues.count - 1) more)" : ""
        return "Config: \(first.path) \(first.message)\(more)"
    }
}
