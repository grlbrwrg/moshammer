extension Configuration {
    /// Checks references, ids, ranges, colours and actions. Returns every problem found.
    ///
    /// - Parameter knownKeyIDs: ids in the key store. When given, `ssh_key` references are checked.
    public func validate(knownKeyIDs: Set<String>? = nil) -> [ConfigIssue] {
        let log = IssueLog()
        validate(into: log, knownKeyIDs: knownKeyIDs)
        return log.issues
    }

    /// The errors that keep `new` (this configuration with the part at `editedPath` changed,
    /// e.g. `profiles[1]`) from being saved: every error in that part, and elsewhere only the
    /// ones this configuration did not have already. A problem in another host, such as its
    /// key missing from the key store, is that host's to fix and does not block this one.
    public func errorsBlocking(_ new: Configuration, editedPath: String, knownKeyIDs: Set<String>?) -> [ConfigIssue] {
        let before = Set(validate(knownKeyIDs: knownKeyIDs).filter { $0.severity == .error }.map { "\($0.path)\n\($0.message)" })
        return new.validate(knownKeyIDs: knownKeyIDs).filter { issue in
            guard issue.severity == .error else { return false }
            let inEditedPart = issue.path == editedPath || issue.path.hasPrefix(editedPath + ".")
                || issue.path.hasPrefix(editedPath + "[")
            return inEditedPart || !before.contains("\(issue.path)\n\(issue.message)")
        }
    }

    static let idRule = "use letters, digits, - and _ only"

    static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.unicodeScalars.allSatisfy { s in
            (s >= "a" && s <= "z") || (s >= "A" && s <= "Z") || (s >= "0" && s <= "9") || s == "_" || s == "-"
        }
    }

    func validate(into log: IssueLog, knownKeyIDs: Set<String>?) {
        Self.checkIDs(profiles.map(\.id), base: "profiles", noun: "profile", log: log)
        Self.checkIDs(keyBars.map(\.id), base: "keybars", noun: "key bar", log: log)
        Self.checkIDs(gestureMaps.map(\.id), base: "gesture_maps", noun: "gesture map", log: log)
        Self.checkIDs(themes.map(\.id), base: "themes", noun: "theme", log: log)
        Self.checkIDs(menus.map(\.id), base: "menus", noun: "menu", log: log)

        // [app]
        if app.lockTimeoutSeconds < 0 {
            log.error("app.lock_timeout_seconds", "must be 0 or more seconds")
        }
        if !AppSettings.allowedWalkingSpeechRate.contains(app.walkingSpeechRate) {
            log.error("app.walking_speech_rate", "must be between 0.5 and 2 (1 = the normal pace)")
        }
        if !AppSettings.allowedOutputFPS.contains(app.outputFPS) {
            log.error("app.output_fps", "must be between 10 and 120 frames a second (120 = no limit)")
        }
        if let d = app.defaultProfile, profile(id: d) == nil {
            log.error("app.default_profile", "refers to profile \"\(d)\", which does not exist\(Self.choices(profiles.map(\.id)))")
        }
        for key in app.walkingVoices.keys.sorted() {
            let p = Path.key("app.walking_voices", key)
            if key.isEmpty {
                log.error(p, "has an empty name; use \"<zellij session>/<tab name>\" or \"<zellij session>\"")
            } else if app.walkingVoices[key]!.isEmpty {
                log.error(p, "has no voice; give a voice identifier or remove the entry")
            }
        }

        // [zellij_actions]
        for name in zellijActions.keys.sorted() {
            let p = Path.key("zellij_actions", name)
            if !Self.isValidID(name) { log.error(p, "\"\(name)\" is not a valid name; \(Self.idRule)") }
            for a in zellijActions[name]!.flattened {
                switch a.kind {
                case .key, .text, .sequence: break
                case .dpad: break  // reported below, with its own message
                default: log.error(p, "may only contain keys, text and sequences (it is sent to Zellij as input)")
                }
            }
            validate(zellijActions[name]!, path: p, log: log)
        }

        for (i, profile) in profiles.enumerated() {
            validate(profile, path: Path.index("profiles", i), log: log, knownKeyIDs: knownKeyIDs)
        }
        validateNewHosts(log: log)
        for (i, bar) in keyBars.enumerated() {
            let p = Path.index("keybars", i)
            if bar.pages.isEmpty { log.warning(Path.key(p, "pages"), "key bar \"\(bar.id)\" has no pages, so it shows no buttons") }
            for (j, page) in bar.pages.enumerated() {
                let pp = Path.index(Path.key(p, "pages"), j)
                for (k, button) in page.buttons.enumerated() {
                    let bp = Path.index(Path.key(pp, "buttons"), k)
                    if button.label.isEmpty { log.error(Path.key(bp, "label"), "must not be empty") }
                    if let symbol = button.symbol, !Self.isValidSymbolName(symbol) {
                        log.error(Path.key(bp, "symbol"), "\"\(symbol)\" is not an SF Symbol name; use lowercase names such as \"mic\" or \"doc.on.clipboard\", or remove it to show the label")
                    }
                    validate(button.action, path: Path.key(bp, "action"), log: log, allowsDpad: true)
                }
            }
        }
        for (i, map) in gestureMaps.enumerated() {
            let p = Path.index("gesture_maps", i)
            for g in Gesture.allCases {
                if let a = map[g] { validate(a, path: Path.key(p, g.rawValue), log: log) }
            }
        }
        for (i, theme) in themes.enumerated() {
            validate(theme, path: Path.index("themes", i), log: log)
        }
        for (i, menu) in menus.enumerated() {
            validate(menu, path: Path.index("menus", i), log: log)
        }
    }

    // MARK: Menus

    static let menuActionPlacement =
        "cannot be used in a menu: a menu entry runs its action once, so use a key, text, sequence, "
        + "zellij, paste, voice or session action"

    static let submenuNesting = "a submenu cannot contain another submenu; menus are one level deep"

    private func validate(_ menu: TerminalMenu, path: String, log: IssueLog) {
        if !TerminalMenu.buttonOpacityRange.contains(menu.buttonOpacity) {
            log.error(Path.key(path, "button_opacity"),
                      "\(TOMLEmitter.float(menu.buttonOpacity)) is out of range; use \(TOMLEmitter.float(TerminalMenu.buttonOpacityRange.lowerBound))–\(TOMLEmitter.float(TerminalMenu.buttonOpacityRange.upperBound))")
        }
        let itemsPath = Path.key(path, "items")
        if menu.items.isEmpty { log.warning(itemsPath, "menu \"\(menu.id)\" has no items, so it shows nothing") }
        for (i, item) in menu.items.enumerated() {
            validate(item, path: Path.index(itemsPath, i), log: log, inSubmenu: false)
        }
    }

    private func validate(_ item: MenuItem, path: String, log: IssueLog, inSubmenu: Bool) {
        func checkLabel(_ label: String, _ symbol: String?) {
            if label.isEmpty { log.error(Path.key(path, "label"), "must not be empty") }
            if let symbol, !Self.isValidSymbolName(symbol) {
                log.error(Path.key(path, "symbol"), "\"\(symbol)\" is not an SF Symbol name; use lowercase names such as \"terminal\" or \"doc.on.clipboard\", or remove it")
            }
        }
        switch item.kind {
        case .builtin:
            break
        case .action(let label, let symbol, let action):
            checkLabel(label, symbol)
            let actionPath = Path.key(path, "action")
            switch action.kind {
            case .dpad: log.error(actionPath, "\"dpad\" (the arrow pad) \(Self.menuActionPlacement)")
            case .modifier: log.error(actionPath, "a sticky modifier \(Self.menuActionPlacement)")
            case .openMenu: log.error(actionPath, "\"open_menu\" \(Self.menuActionPlacement)")
            default: validate(action, path: actionPath, log: log)
            }
        case .submenu(let label, let symbol, let items):
            if inSubmenu {
                log.error(path, Self.submenuNesting)
                return
            }
            checkLabel(label, symbol)
            let itemsPath = Path.key(path, "items")
            if items.isEmpty { log.warning(itemsPath, "the submenu has no items, so it is not shown") }
            for (i, child) in items.enumerated() {
                validate(child, path: Path.index(itemsPath, i), log: log, inSubmenu: true)
            }
        }
    }

    /// SF Symbol names are ASCII letters, digits and dots (`arrow.up`, `doc.on.clipboard`,
    /// `1.circle`). Whether a name exists is only known on the device; an unknown one shows the label.
    static func isValidSymbolName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.hasSuffix(".") && name.unicodeScalars.allSatisfy { s in
            (s >= "a" && s <= "z") || (s >= "A" && s <= "Z") || (s >= "0" && s <= "9") || s == "."
        }
    }

    private static func choices(_ ids: [String]) -> String {
        ids.isEmpty ? "" : "; available: \(ids.joined(separator: ", "))"
    }

    private static func checkIDs(_ ids: [String], base: String, noun: String, log: IssueLog) {
        var seen: [String: Int] = [:]
        for (i, id) in ids.enumerated() {
            let p = Path.key(Path.index(base, i), "id")
            if id.isEmpty { continue }  // reported as missing while decoding
            if !isValidID(id) { log.error(p, "\"\(id)\" is not a valid id; \(idRule)") }
            if let first = seen[id] {
                log.error(p, "duplicate \(noun) id \"\(id)\" (also used by \(base)[\(first)])")
            } else {
                seen[id] = i
            }
        }
    }

    private func validate(_ p: Profile, path: String, log: IssueLog, knownKeyIDs: Set<String>?) {
        func at(_ k: String) -> String { Path.key(path, k) }
        if p.host.isEmpty { log.error(at("host"), "must not be empty") }
        if p.user.isEmpty { log.error(at("user"), "must not be empty") }
        if !(1...65535).contains(p.port) { log.error(at("port"), "\(p.port) is not a valid port; use 1–65535") }
        if keyBar(id: p.keyBar) == nil {
            log.error(at("keybar"), "refers to key bar \"\(p.keyBar)\", which does not exist\(Self.choices(keyBars.map(\.id)))")
        }
        if gestureMap(id: p.gestures) == nil {
            log.error(at("gestures"), "refers to gesture map \"\(p.gestures)\", which does not exist\(Self.choices(gestureMaps.map(\.id)))")
        }
        if theme(id: p.theme) == nil {
            log.error(at("theme"), "refers to theme \"\(p.theme)\", which does not exist\(Self.choices(themes.map(\.id)))")
        }
        if let id = p.menu, menu(id: id) == nil, id != Presets.defaultMenuID {
            // `default` without an entry is the built-in default menu.
            log.error(at("menu"), "refers to menu \"\(id)\", which does not exist\(Self.choices(menus.map(\.id)))")
        }
        let shown = menu(for: p)
        if shown.buttonPosition == .hidden, !canOpenMenuWithoutButton(p) {
            log.warning(at("menu"), "menu \"\(shown.id)\" hides its button, but neither key bar \"\(p.keyBar)\" nor gesture map \"\(p.gestures)\" has an \"open_menu\" action; the button is shown at the top right anyway, so the menu stays reachable")
        }
        if let key = p.sshKey, let known = knownKeyIDs, !known.contains(key) {
            log.error(at("ssh_key"), "refers to key \"\(key)\", which is not in the key store\(Self.choices(known.sorted()))")
        }

        let sp = at("scroll")
        validate(p.scroll, path: sp, log: log)
        if p.scroll.mode == .scrollback && p.transport == .mosh {
            log.warning(Path.key(sp, "mode"), "\"scrollback\" needs SSH; Mosh sessions have no local scrollback")
        }

        let mp = at("mosh")
        if let cmd = p.mosh.serverCommand, cmd.isEmpty {
            log.error(Path.key(mp, "server_command"), "must not be empty; remove it to use mosh-server")
        }
        if let r = p.mosh.udpPortRange {
            if !(1...65535).contains(r.first) || !(1...65535).contains(r.last) || r.first > r.last {
                log.error(Path.key(mp, "udp_port_range"), "[\(r.first), \(r.last)] is not a valid range; use [first, last] with 1 ≤ first ≤ last ≤ 65535")
            }
        }
        if p.mosh.locale.isEmpty { log.error(Path.key(mp, "locale"), "must not be empty, e.g. \"en_US.UTF-8\"") }
    }

    private func validate(_ s: ScrollSettings, path sp: String, log: IssueLog) {
        if !(s.pixelsPerStep > 0) { log.error(Path.key(sp, "pixels_per_step"), "must be greater than 0") }
        if !(s.acceleration > 0) { log.error(Path.key(sp, "acceleration"), "must be greater than 0 (1.0 = no acceleration)") }
        if s.mode == .keys {
            if s.up == nil { log.error(Path.key(sp, "up"), "is required when mode = \"keys\"") }
            if s.down == nil { log.error(Path.key(sp, "down"), "is required when mode = \"keys\"") }
        }
        if let up = s.up { validate(up, path: Path.key(sp, "up"), log: log) }
        if let down = s.down { validate(down, path: Path.key(sp, "down"), log: log) }
    }

    /// `[new_hosts]` (ADR 0029). A reference to something that does not exist is only a
    /// warning: no host uses it yet, and "Add host" takes the built-in default instead.
    private func validateNewHosts(log: IssueLog) {
        let d = newHosts
        if let id = d.keyBar, keyBar(id: id) == nil {
            log.warning("new_hosts.keybar", "refers to key bar \"\(id)\", which does not exist; new hosts get \"\(Presets.claudeZellijKeyBarID)\"\(Self.choices(keyBars.map(\.id)))")
        }
        if let id = d.gestures, gestureMap(id: id) == nil {
            log.warning("new_hosts.gestures", "refers to gesture map \"\(id)\", which does not exist; new hosts get \"\(Presets.defaultGestureMapID)\"\(Self.choices(gestureMaps.map(\.id)))")
        }
        if let id = d.theme, theme(id: id) == nil {
            log.warning("new_hosts.theme", "refers to theme \"\(id)\", which does not exist; new hosts get \"\(Presets.defaultThemeID)\"\(Self.choices(themes.map(\.id)))")
        }
        if let id = d.menu, !newHostMenuExists(id) {
            log.warning("new_hosts.menu", "refers to menu \"\(id)\", which does not exist; new hosts get the default menu\(Self.choices(menus.map(\.id)))")
        }
        if let scroll = d.scroll { validate(scroll, path: "new_hosts.scroll", log: log) }
    }

    private func validate(_ t: Theme, path: String, log: IssueLog) {
        func at(_ k: String) -> String { Path.key(path, k) }
        if t.fontFamily.isEmpty {
            log.error(at("font_family"), "must not be empty")
        } else if !FontCatalog.isKnown(t.fontFamily) {
            log.warning(at("font_family"), "\"\(t.fontFamily)\" is not one of the app's fonts (\(FontCatalog.familyNames.joined(separator: ", "))); it is used if iOS has a font of that name, otherwise the system monospaced font")
        }
        if !Theme.fontSizeRange.contains(t.fontSize) {
            log.error(at("font_size"), "\(t.fontSize) is out of range; use \(Int(Theme.fontSizeRange.lowerBound))–\(Int(Theme.fontSizeRange.upperBound))")
        }
        for (key, value) in [("foreground", t.foreground), ("background", t.background), ("cursor", t.cursor)]
        where !value.isEmpty && RGBColor(hex: value) == nil {
            log.error(at(key), Self.badColour(value))
        }
        if let selection = t.selection, RGBColor(hex: selection) == nil {
            log.error(at("selection"), Self.badColour(selection))
        }
        // Element errors first: `dedupe` drops errors below a path that already has one.
        for (i, c) in t.palette.enumerated() where !c.isEmpty && RGBColor(hex: c) == nil {
            log.error(Path.index(at("palette"), i), Self.badColour(c))
        }
        if t.palette.count != 16 {
            log.error(at("palette"), "has \(t.palette.count) colours; it needs exactly 16 (8 normal, then 8 bright)")
        }
    }

    private static func badColour(_ s: String) -> String {
        "\"\(s)\" is not a colour; use #rrggbb, e.g. \"#1e1e2e\""
    }

    static let dpadPlacement =
        "\"dpad\" (the arrow pad) only works as the action of a key bar button; "
        + "it cannot be used in a gesture, a sequence, a scroll key or [zellij_actions]"

    /// - Parameter allowsDpad: true only for the action of a key bar button itself (not for the
    ///   steps of its sequence).
    private func validate(_ action: Action, path: String, log: IssueLog, allowsDpad: Bool = false) {
        switch action.kind {
        case .key(let chord):
            if !chord.isValidKey {
                log.error(Path.key(path, "key"), "unknown key \"\(chord.key)\"; use a single character or one of: \(KeyChord.namedKeys.joined(separator: ", "))")
            }
        case .text(let s, let enter):
            if s.isEmpty && !enter { log.error(Path.key(path, "text"), "must not be empty (or set enter = true)") }
        case .sequence(let steps, let delay):
            let seqPath = action.extra.isEmpty && delay == 0 ? path : Path.key(path, "sequence")
            if steps.isEmpty { log.error(seqPath, "sequence must contain at least one action") }
            if !(0...5000).contains(delay) { log.error(Path.key(path, "delay_ms"), "must be between 0 and 5000") }
            for (i, step) in steps.enumerated() { validate(step, path: Path.index(seqPath, i), log: log) }
        case .switchSession(.index(let i)):
            if i < 1 { log.error(Path.key(path, "switch_session"), "session numbers start at 1") }
        case .zellij(let name):
            if zellijActions[name] == nil {
                log.error(Path.key(path, "zellij"), "unknown Zellij action \"\(name)\"; define it in [zellij_actions]\(Self.choices(zellijActions.keys.sorted()))")
            }
        case .dpad:
            if !allowsDpad { log.error(path, Self.dpadPlacement) }
        case .modifier, .paste, .voice, .voiceLanguageToggle, .switchSession, .openSessionPicker, .openMenu:
            break
        }
    }
}
