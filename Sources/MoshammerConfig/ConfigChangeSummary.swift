/// What differs between two configurations, at the level of the model (hosts, key bar
/// buttons, gestures, …), not of the text. Shown before a config pulled from a host is
/// applied (ADR 0017).
///
/// Lines that change where the app connects, what it runs, or what a remote program may do
/// are marked `sensitive`; they are listed first in their group and are never cut off.
public struct ConfigChangeSummary: Sendable, Equatable {
    public struct Line: Sendable, Equatable {
        public var text: String
        public var sensitive: Bool

        public init(_ text: String, sensitive: Bool = false) {
            self.text = text
            self.sensitive = sensitive
        }
    }

    public struct Group: Sendable, Equatable, Identifiable {
        public var title: String
        public var lines: [Line]
        public var id: String { title }

        public init(title: String, lines: [Line]) {
            self.title = title
            self.lines = lines
        }
    }

    /// Groups with at least one line, in a fixed order: hosts, key bars, gesture maps,
    /// menus, Zellij actions, themes, app settings, new hosts, other.
    public var groups: [Group]

    public init(groups: [Group] = []) {
        self.groups = groups
    }

    public var isEmpty: Bool { groups.isEmpty }
    public var lineCount: Int { groups.reduce(0) { $0 + $1.lines.count } }
    public var sensitiveCount: Int { groups.reduce(0) { $0 + $1.lines.filter(\.sensitive).count } }

    /// "3 changes, 1 of them sensitive", "No changes".
    public var headline: String {
        let n = lineCount
        if n == 0 { return "No changes" }
        let changes = n == 1 ? "1 change" : "\(n) changes"
        let s = sensitiveCount
        if s == 0 { return changes }
        return n == 1 ? "1 change, sensitive" : "\(changes), \(s) of them sensitive"
    }

    public static let defaultMaxLinesPerGroup = 12

    /// At most `maxLinesPerGroup` lines per group, then "and N more". Sensitive lines are all
    /// kept, whatever the limit.
    public func limited(maxLinesPerGroup: Int = defaultMaxLinesPerGroup) -> ConfigChangeSummary {
        ConfigChangeSummary(groups: groups.map { group in
            let sensitive = group.lines.filter(\.sensitive)
            let rest = group.lines.filter { !$0.sensitive }
            let room = max(0, maxLinesPerGroup - sensitive.count)
            guard rest.count > room else { return group }
            let hidden = rest.count - room
            return Group(title: group.title, lines: sensitive + rest.prefix(room) + [Line("and \(hidden) more")])
        })
    }

    /// Plain text: a title per group, one indented line per change, sensitive ones with `!`.
    public func rendered(maxLinesPerGroup: Int = defaultMaxLinesPerGroup) -> String {
        if isEmpty { return "No changes." }
        var out: [String] = []
        for group in limited(maxLinesPerGroup: maxLinesPerGroup).groups {
            out.append(group.title)
            for line in group.lines { out.append((line.sensitive ? "  ! " : "  ") + line.text) }
        }
        return out.joined(separator: "\n")
    }
}

extension Action {
    /// What the action does, as a phrase: `types "git status" + Enter`, `presses Ctrl+T`,
    /// `presses Ctrl+T, then presses L`. For change summaries.
    public var readableDescription: String {
        switch kind {
        case .key(let chord): return "presses \(chord.displayName)"
        case .text(let text, let enter):
            return "types \"\(Self.shortened(TextEscapes.readable(text)))\"" + (enter ? " + Enter" : "")
        case .sequence(let steps, let delay):
            if steps.isEmpty { return "does nothing (empty sequence)" }
            return steps.map(\.readableDescription).joined(separator: ", then ")
                + (delay > 0 ? " (\(delay) ms apart)" : "")
        case .modifier(let m): return "sticky \(m == .ctrl ? "Ctrl" : "Alt")"
        case .paste: return "pastes the clipboard"
        case .voice: return "starts voice input"
        case .voiceLanguageToggle: return "toggles the voice language"
        case .openSessionPicker: return "opens the session picker"
        case .openMenu: return "opens the terminal menu"
        case .switchSession(.next): return "switches to the next session"
        case .switchSession(.previous): return "switches to the previous session"
        case .switchSession(.index(let i)): return "switches to session \(i)"
        case .zellij(let name): return "runs Zellij action \(name)"
        case .dpad: return "shows the arrow pad"
        }
    }

    private static func shortened(_ text: String, limit: Int = 80) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }
}

extension Configuration {
    /// The changes that turn this configuration into `new`.
    public func changes(to new: Configuration) -> ConfigChangeSummary {
        var groups: [ConfigChangeSummary.Group] = []
        func add(_ title: String, _ lines: [ConfigChangeSummary.Line]) {
            guard !lines.isEmpty else { return }
            // Sensitive lines first; otherwise in the order found.
            groups.append(.init(title: title, lines: lines.filter(\.sensitive) + lines.filter { !$0.sensitive }))
        }
        add("Hosts", ChangeBuilder.hosts(profiles, new.profiles))
        add("Key bars", ChangeBuilder.keyBars(keyBars, new.keyBars))
        add("Gesture maps", ChangeBuilder.gestureMaps(gestureMaps, new.gestureMaps))
        add("Menus", ChangeBuilder.menus(menus, new.menus))
        add("Zellij actions", ChangeBuilder.zellij(zellijActions, new.zellijActions))
        add("Themes", ChangeBuilder.themes(themes, new.themes))
        add("App settings", ChangeBuilder.app(app, new.app))
        add("New hosts", ChangeBuilder.newHosts(newHosts, new.newHosts))
        if extra != new.extra {
            add("Other", [.init("unknown top-level keys changed: \(ChangeBuilder.keyNames(extra, new.extra))")])
        }
        return ConfigChangeSummary(groups: groups)
    }
}

private typealias Line = ConfigChangeSummary.Line

private enum ChangeBuilder {
    // MARK: Helpers

    static func q(_ s: String) -> String { "\"\(s)\"" }
    static func opt(_ s: String?) -> String { s.map(q) ?? "none" }

    static func number(_ x: Double) -> String { TOMLEmitter.float(x) }

    /// The keys whose value differs between two tables of unknown keys.
    static func keyNames(_ old: TOMLTable, _ new: TOMLTable) -> String {
        Set(old.keys).union(new.keys).filter { old[$0] != new[$0] }.sorted().joined(separator: ", ")
    }

    /// Collects "field old → new" lines for one item.
    struct Fields {
        let prefix: String
        var lines: [Line] = []

        mutating func field<T: Equatable>(_ name: String, _ old: T, _ new: T, sensitive: Bool = false,
                                          _ show: (T) -> String) {
            guard old != new else { return }
            lines.append(Line("\(prefix): \(name) \(show(old)) → \(show(new))", sensitive: sensitive))
        }

        mutating func action(_ name: String, _ old: Action?, _ new: Action?, sensitive: Bool = false) {
            guard old != new else { return }
            switch (old, new) {
            case (nil, let n?): lines.append(Line("\(prefix): \(name) added: \(n.readableDescription)", sensitive: sensitive))
            case (let o?, nil): lines.append(Line("\(prefix): \(name) removed (was: \(o.readableDescription))", sensitive: sensitive))
            case (let o?, let n?):
                lines.append(Line("\(prefix): \(name) now \(n.readableDescription) (was: \(o.readableDescription))",
                                  sensitive: sensitive))
            default: break
            }
        }

        mutating func extra(_ old: TOMLTable, _ new: TOMLTable, in table: String = "") {
            guard old != new else { return }
            let place = table.isEmpty ? "" : " in \(table)"
            lines.append(Line("\(prefix): unknown keys changed\(place): \(ChangeBuilder.keyNames(old, new))"))
        }
    }

    /// Items matched by id: added (in `new`'s order), changed, then removed.
    static func byID<T: Identifiable>(_ old: [T], _ new: [T], added: (T) -> [Line], removed: (T) -> [Line],
                                      changed: (T, T) -> [Line]) -> [Line] where T.ID == String {
        var lines: [Line] = []
        let oldByID = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let newIDs = Set(new.map(\.id))
        for item in new {
            if let before = oldByID[item.id] { lines += changed(before, item) } else { lines += added(item) }
        }
        for item in old where !newIDs.contains(item.id) { lines += removed(item) }
        return lines
    }

    // MARK: Hosts

    static func title(_ p: Profile) -> String { p.name == p.id ? p.id : "\(p.name) (\(p.id))" }

    static func hosts(_ old: [Profile], _ new: [Profile]) -> [Line] {
        byID(old, new,
             added: { p in
                 var text = "added \(title(p)): \(p.user)@\(p.host):\(p.port) over \(p.transport.rawValue), "
                 text += p.sshKey.map { "key \(q($0))" } ?? "password sign-in"
                 text += p.startupCommand.isEmpty ? ", plain shell" : ", startup command \(q(p.startupCommand))"
                 return [Line(text, sensitive: true)]
             },
             removed: { p in [Line("removed \(title(p)) (a saved password for it is deleted)", sensitive: true)] },
             changed: hostChanges)
    }

    static func hostChanges(_ o: Profile, _ n: Profile) -> [Line] {
        var f = Fields(prefix: title(n))
        f.field("host", o.host, n.host, sensitive: true, q)
        f.field("port", o.port, n.port, sensitive: true) { "\($0)" }
        f.field("user", o.user, n.user, sensitive: true, q)
        f.field("transport", o.transport, n.transport, sensitive: true) { $0.rawValue }
        f.field("ssh_key", o.sshKey, n.sshKey, sensitive: true, opt)
        f.field("startup_command", o.startupCommand, n.startupCommand, sensitive: true, q)
        f.field("clipboard_osc52", o.clipboardOSC52, n.clipboardOSC52, sensitive: true) { $0.rawValue }
        f.field("paste_confirm_multiline", o.pasteConfirmMultiline, n.pasteConfirmMultiline, sensitive: true) { "\($0)" }
        f.field("mosh.server_command", o.mosh.serverCommand, n.mosh.serverCommand, sensitive: true, opt)
        f.field("mosh.udp_port_range", o.mosh.udpPortRange, n.mosh.udpPortRange, sensitive: true) {
            $0.map { "\($0.first)–\($0.last)" } ?? "none"
        }
        f.field("mosh.locale", o.mosh.locale, n.mosh.locale, q)
        f.field("name", o.name, n.name, q)
        f.field("keybar", o.keyBar, n.keyBar, q)
        f.field("gestures", o.gestures, n.gestures, q)
        f.field("theme", o.theme, n.theme, q)
        f.field("menu", o.menu, n.menu) { $0.map(q) ?? "the default" }
        f.field("mosh.prediction", o.moshPrediction, n.moshPrediction) { $0.rawValue }
        f.field("scroll.mode", o.scroll.mode, n.scroll.mode) { $0.rawValue }
        f.field("scroll.pixels_per_step", o.scroll.pixelsPerStep, n.scroll.pixelsPerStep, number)
        f.field("scroll.acceleration", o.scroll.acceleration, n.scroll.acceleration, number)
        f.action("scroll.up", o.scroll.up, n.scroll.up)
        f.action("scroll.down", o.scroll.down, n.scroll.down)
        f.field("voice.language", o.voice.language, n.voice.language) { $0.rawValue }
        f.field("voice.mode", o.voice.mode, n.voice.mode) { $0.rawValue }
        f.field("voice.activation", o.voice.activation, n.voice.activation) { $0.rawValue }
        f.extra(o.extra, n.extra)
        f.extra(o.scroll.extra, n.scroll.extra, in: "scroll")
        f.extra(o.voice.extra, n.voice.extra, in: "voice")
        f.extra(o.mosh.extra, n.mosh.extra, in: "mosh")
        return f.lines
    }

    // MARK: Key bars

    static func title(_ b: KeyBar) -> String { b.name == b.id ? b.id : "\(b.name) (\(b.id))" }

    static func keyBars(_ old: [KeyBar], _ new: [KeyBar]) -> [Line] {
        byID(old, new,
             added: { bar in
                 let count = bar.pages.reduce(0) { $0 + $1.buttons.count }
                 var lines = [Line("added \(title(bar)): \(plural(bar.pages.count, "page")), \(plural(count, "button"))")]
                 for (i, page) in bar.pages.enumerated() {
                     lines += page.buttons.map { Line("\(title(bar)), \(pageName(i, page)): button \(button($0))") }
                 }
                 return lines
             },
             removed: { [Line("removed \(title($0))")] },
             changed: keyBarChanges)
    }

    static func plural(_ n: Int, _ noun: String) -> String { n == 1 ? "1 \(noun)" : "\(n) \(noun)s" }

    static func pageName(_ index: Int, _ page: KeyBarPage?) -> String {
        if let name = page?.name, !name.isEmpty { return "page \(index + 1) \(q(name))" }
        return "page \(index + 1)"
    }

    static func button(_ b: KeyBarButton) -> String {
        "\(q(b.label)): \(b.action.readableDescription)"
    }

    static func keyBarChanges(_ o: KeyBar, _ n: KeyBar) -> [Line] {
        var f = Fields(prefix: title(n))
        f.field("name", o.name, n.name, q)
        f.extra(o.extra, n.extra)
        var lines = f.lines
        let bar = title(n)

        // Buttons that left one page and buttons that arrived on one, to pair up as moves.
        var gone: [(page: Int, button: KeyBarButton)] = []
        var come: [(page: Int, button: KeyBarButton)] = []
        var pageLines: [Line] = []

        for i in 0..<max(o.pages.count, n.pages.count) {
            let before = i < o.pages.count ? o.pages[i] : nil
            let after = i < n.pages.count ? n.pages[i] : nil
            let place = "\(bar), \(pageName(i, after ?? before))"
            if before == nil { pageLines.append(Line("\(place): page added")) }
            if after == nil { pageLines.append(Line("\(place): page removed")) }
            if let before, let after {
                if before.name != after.name {
                    pageLines.append(Line("\(place): page name \(opt(before.name)) → \(opt(after.name))"))
                }
                if before.extra != after.extra {
                    pageLines.append(Line("\(place): unknown keys changed: \(keyNames(before.extra, after.extra))"))
                }
            }
            var (removed, added) = difference(before?.buttons ?? [], after?.buttons ?? [])
            // Same label on the same page: the button was edited.
            for r in removed {
                // An identical button further along is a move, handled below.
                if added.contains(r) { continue }
                guard let j = added.firstIndex(where: { $0.label == r.label && !removed.contains($0) }) else { continue }
                let a = added.remove(at: j)
                if let k = removed.firstIndex(of: r) { removed.remove(at: k) }
                if a.action != r.action {
                    pageLines.append(Line("\(place): button \(q(a.label)) now \(a.action.readableDescription) (was: \(r.action.readableDescription))"))
                } else if a.symbol != r.symbol {
                    pageLines.append(Line("\(place): button \(q(a.label)): symbol \(opt(r.symbol)) → \(opt(a.symbol))"))
                } else {
                    pageLines.append(Line("\(place): button \(q(a.label)): unknown keys changed"))
                }
            }
            gone += removed.map { (i, $0) }
            come += added.map { (i, $0) }
        }
        // An identical button that went and came is a move (within a page or across pages).
        for g in gone {
            if let j = come.firstIndex(where: { $0.button == g.button }) {
                let c = come.remove(at: j)
                let to = pageName(c.page, c.page < n.pages.count ? n.pages[c.page] : nil)
                pageLines.append(Line(c.page == g.page
                    ? "\(bar), \(to): button \(q(g.button.label)) moved"
                    : "\(bar): button \(q(g.button.label)) moved to \(to)"))
            } else {
                let from = pageName(g.page, g.page < o.pages.count ? o.pages[g.page] : nil)
                pageLines.append(Line("\(bar), \(from): removed button \(button(g.button))"))
            }
        }
        for c in come {
            let to = pageName(c.page, c.page < n.pages.count ? n.pages[c.page] : nil)
            pageLines.append(Line("\(bar), \(to): added button \(button(c.button))"))
        }
        // Added buttons first: they are what a reviewer most wants to read.
        lines += pageLines.filter { $0.text.contains(": added button ") }
        lines += pageLines.filter { !$0.text.contains(": added button ") }
        return lines
    }

    /// The elements of `old` not in the longest common subsequence, and those of `new`.
    static func difference<T: Equatable>(_ old: [T], _ new: [T]) -> (removed: [T], added: [T]) {
        var lcs = Array(repeating: Array(repeating: 0, count: new.count + 1), count: old.count + 1)
        for i in stride(from: old.count - 1, through: 0, by: -1) {
            for j in stride(from: new.count - 1, through: 0, by: -1) {
                lcs[i][j] = old[i] == new[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
            }
        }
        var removed: [T] = [], added: [T] = []
        var i = 0, j = 0
        while i < old.count || j < new.count {
            if i < old.count, j < new.count, old[i] == new[j] {
                i += 1; j += 1
            } else if j < new.count, i == old.count || lcs[i][j + 1] >= lcs[i + 1][j] {
                added.append(new[j]); j += 1
            } else {
                removed.append(old[i]); i += 1
            }
        }
        return (removed, added)
    }

    // MARK: Gesture maps, Zellij actions

    static func title(_ m: GestureMap) -> String { m.name == m.id ? m.id : "\(m.name) (\(m.id))" }

    static func gestureMaps(_ old: [GestureMap], _ new: [GestureMap]) -> [Line] {
        byID(old, new,
             added: { map in
                 [Line("added \(title(map))")] + Gesture.allCases.compactMap { g in
                     map.actions[g].map { Line("\(title(map)): \(g.rawValue) \($0.readableDescription)") }
                 }
             },
             removed: { [Line("removed \(title($0))")] },
             changed: { o, n in
                 var f = Fields(prefix: title(n))
                 f.field("name", o.name, n.name, q)
                 for g in Gesture.allCases { f.action(g.rawValue, o.actions[g], n.actions[g]) }
                 f.extra(o.extra, n.extra)
                 return f.lines
             })
    }

    // MARK: Menus

    static func title(_ m: TerminalMenu) -> String { m.name == m.id ? m.id : "\(m.name) (\(m.id))" }

    /// `Hosts`, `"gs": types "git status" + Enter`, `submenu "Zellij" (2 items)`, `a divider`.
    static func menuItem(_ item: MenuItem) -> String {
        switch item.kind {
        case .builtin(.divider): "a divider"
        case .builtin(let builtin): "\(builtin.title) (\(builtin.rawValue))"
        case .action(let label, _, let action): "\(q(label)): \(action.readableDescription)"
        case .submenu(let label, _, let items): "submenu \(q(label)) (\(plural(items.count, "item")))"
        }
    }

    static func button(_ m: TerminalMenu) -> String {
        "button \(m.buttonPosition.rawValue), \(m.buttonStyle.rawValue), opacity \(number(m.buttonOpacity))"
    }

    static func menus(_ old: [TerminalMenu], _ new: [TerminalMenu]) -> [Line] {
        byID(old, new,
             added: { menu in
                 [Line("added \(title(menu)): \(plural(menu.items.count, "item")), \(button(menu))")]
                     + menuItemLines(menu.items, place: title(menu), verb: "item")
             },
             removed: { [Line("removed \(title($0))")] },
             changed: { o, n in
                 var f = Fields(prefix: title(n))
                 f.field("name", o.name, n.name, q)
                 f.field("button_position", o.buttonPosition, n.buttonPosition) { $0.rawValue }
                 f.field("button_opacity", o.buttonOpacity, n.buttonOpacity, number)
                 f.field("button_style", o.buttonStyle, n.buttonStyle) { $0.rawValue }
                 f.extra(o.extra, n.extra)
                 return f.lines + menuItemChanges(o.items, n.items, place: title(n))
             })
    }

    /// The custom entries and submenus of a new menu (built-ins are counted, not listed).
    static func menuItemLines(_ items: [MenuItem], place: String, verb: String) -> [Line] {
        items.flatMap { item -> [Line] in
            switch item.kind {
            case .builtin: return []
            case .action: return [Line("\(place): \(verb) \(menuItem(item))")]
            case .submenu(let label, _, let children):
                return [Line("\(place): \(verb) \(menuItem(item))")]
                    + menuItemLines(children, place: "\(place), submenu \(q(label))", verb: verb)
            }
        }
    }

    static func menuItemChanges(_ old: [MenuItem], _ new: [MenuItem], place: String) -> [Line] {
        var lines: [Line] = []
        var (removed, added) = difference(old, new)
        // Same label and same kind of item: it was edited.
        for r in removed {
            if added.contains(r) { continue }
            guard case .builtin = r.kind else {
                guard let j = added.firstIndex(where: { $0.label == r.label && $0.isSubmenu == r.isSubmenu && !removed.contains($0) })
                else { continue }
                let a = added.remove(at: j)
                if let k = removed.firstIndex(of: r) { removed.remove(at: k) }
                switch (r.kind, a.kind) {
                case (.submenu(let label, let oldSymbol, let oldItems), .submenu(_, let newSymbol, let newItems)):
                    if oldSymbol != newSymbol {
                        lines.append(Line("\(place): submenu \(q(label)): symbol \(opt(oldSymbol)) → \(opt(newSymbol))"))
                    }
                    lines += menuItemChanges(oldItems, newItems, place: "\(place), submenu \(q(label))")
                    if r.extra != a.extra { lines.append(Line("\(place): submenu \(q(label)): unknown keys changed")) }
                case (.action(let label, let oldSymbol, let oldAction), .action(_, let newSymbol, let newAction)):
                    if oldAction != newAction {
                        lines.append(Line("\(place): item \(q(label)) now \(newAction.readableDescription) (was: \(oldAction.readableDescription))"))
                    } else if oldSymbol != newSymbol {
                        lines.append(Line("\(place): item \(q(label)): symbol \(opt(oldSymbol)) → \(opt(newSymbol))"))
                    } else {
                        lines.append(Line("\(place): item \(q(label)): unknown keys changed"))
                    }
                default: break
                }
                continue
            }
        }
        // An identical item that went and came is a move. Dividers only count.
        var dividersChanged = false
        for r in removed {
            if r.kind == .builtin(.divider) {
                dividersChanged = true
            } else if let j = added.firstIndex(of: r) {
                added.remove(at: j)
                lines.append(Line("\(place): moved \(menuItem(r))"))
            } else {
                lines.append(Line("\(place): removed \(menuItem(r))"))
            }
        }
        var addedLines: [Line] = []
        for a in added {
            if a.kind == .builtin(.divider) {
                dividersChanged = true
            } else {
                addedLines.append(Line("\(place): added \(menuItem(a))"))
                if case .submenu(let label, _, let children) = a.kind {
                    addedLines += menuItemLines(children, place: "\(place), submenu \(q(label))", verb: "added")
                }
            }
        }
        if dividersChanged {
            lines.append(Line("\(place): dividers changed"))
        }
        // Added entries first: they are what a reviewer most wants to read.
        return addedLines + lines
    }

    static func zellij(_ old: [String: Action], _ new: [String: Action]) -> [Line] {
        var lines: [Line] = []
        for name in new.keys.sorted() {
            guard let n = new[name] else { continue }
            if let o = old[name] {
                if o != n { lines.append(Line("\(name) now \(n.readableDescription) (was: \(o.readableDescription))")) }
            } else {
                lines.append(Line("added \(name): \(n.readableDescription)"))
            }
        }
        for name in old.keys.sorted() where new[name] == nil { lines.append(Line("removed \(name)")) }
        return lines
    }

    // MARK: Themes, app

    static func title(_ t: Theme) -> String { t.name == t.id ? t.id : "\(t.name) (\(t.id))" }

    static let paletteNames = ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white"]

    static func themes(_ old: [Theme], _ new: [Theme]) -> [Line] {
        byID(old, new,
             added: { [Line("added \(title($0)): \($0.fontFamily) \(number($0.fontSize)), \($0.foreground) on \($0.background)")] },
             removed: { [Line("removed \(title($0))")] },
             changed: { o, n in
                 var f = Fields(prefix: title(n))
                 f.field("name", o.name, n.name, q)
                 f.field("font_family", o.fontFamily, n.fontFamily, q)
                 f.field("font_size", o.fontSize, n.fontSize, number)
                 f.field("foreground", o.foreground, n.foreground) { $0 }
                 f.field("background", o.background, n.background) { $0 }
                 f.field("cursor", o.cursor, n.cursor) { $0 }
                 f.field("selection", o.selection, n.selection) { $0 ?? "automatic" }
                 if o.palette != n.palette {
                     let changed = (0..<max(o.palette.count, n.palette.count)).filter { i in
                         (i < o.palette.count ? o.palette[i] : nil) != (i < n.palette.count ? n.palette[i] : nil)
                     }
                     if o.palette.count == n.palette.count, changed.count <= 4 {
                         for i in changed {
                             let name = i < 16 ? (i >= 8 ? "bright " : "") + paletteNames[i % 8] : "colour"
                             f.lines.append(Line("\(f.prefix): palette[\(i)] (\(name)) \(o.palette[i]) → \(n.palette[i])"))
                         }
                     } else {
                         f.lines.append(Line("\(f.prefix): palette: \(plural(changed.count, "colour")) changed"))
                     }
                 }
                 f.extra(o.extra, n.extra)
                 return f.lines
             })
    }

    /// `[new_hosts]`: what runs on a new host is sensitive, as a host's startup command is.
    static func newHosts(_ o: NewHostDefaults, _ n: NewHostDefaults) -> [Line] {
        var f = Fields(prefix: "new_hosts")
        let shown: (String?) -> String = { $0.map(q) ?? "the default" }
        f.field("startup_command", o.startupCommand, n.startupCommand, sensitive: true, shown)
        f.field("keybar", o.keyBar, n.keyBar, shown)
        f.field("gestures", o.gestures, n.gestures, shown)
        f.field("theme", o.theme, n.theme, shown)
        f.field("menu", o.menu, n.menu, shown)
        let (os, ns) = (o.scroll ?? ScrollSettings(), n.scroll ?? ScrollSettings())
        f.field("scroll.mode", os.mode, ns.mode) { $0.rawValue }
        f.field("scroll.pixels_per_step", os.pixelsPerStep, ns.pixelsPerStep, number)
        f.field("scroll.acceleration", os.acceleration, ns.acceleration, number)
        f.action("scroll.up", os.up, ns.up)
        f.action("scroll.down", os.down, ns.down)
        f.extra(o.extra, n.extra)
        f.extra(os.extra, ns.extra, in: "scroll")
        return f.lines.map { Line(String($0.text.dropFirst("new_hosts: ".count)), sensitive: $0.sensitive) }
    }

    static func app(_ o: AppSettings, _ n: AppSettings) -> [Line] {
        var f = Fields(prefix: "app")
        f.field("lock_enabled", o.lockEnabled, n.lockEnabled, sensitive: true) { "\($0)" }
        f.field("lock_timeout_seconds", o.lockTimeoutSeconds, n.lockTimeoutSeconds, sensitive: true) { "\($0)" }
        f.field("link_open_mode", o.linkOpenMode, n.linkOpenMode, sensitive: true) { $0.rawValue }
        f.field("default_profile", o.defaultProfile, n.defaultProfile, opt)
        f.field("keybar_haptics", o.keybarHaptics, n.keybarHaptics) { "\($0)" }
        f.field("output_fps", o.outputFPS, n.outputFPS) { "\($0)" }
        f.field("walking_mode", o.walkingMode, n.walkingMode) { "\($0)" }
        f.field("walking_read_back", o.walkingReadBack, n.walkingReadBack) { "\($0)" }
        f.field("walking_talk_over", o.walkingTalkOver, n.walkingTalkOver) { $0.rawValue }
        f.field("walking_speech_rate", o.walkingSpeechRate, n.walkingSpeechRate) { "\($0)" }
        for key in Set(o.walkingVoices.keys).union(n.walkingVoices.keys).sorted() {
            let name = "walking_voices \(q(key))"
            switch (o.walkingVoices[key], n.walkingVoices[key]) {
            case (nil, let new?): f.lines.append(Line("\(f.prefix): \(name) added: \(q(new))"))
            case (let old?, nil): f.lines.append(Line("\(f.prefix): \(name) removed (was: \(q(old)))"))
            case (let old?, let new?) where old != new:
                f.lines.append(Line("\(f.prefix): \(name) now \(q(new)) (was: \(q(old)))"))
            default: break
            }
        }
        f.extra(o.extra, n.extra)
        return f.lines.map { Line(String($0.text.dropFirst("app: ".count)), sensitive: $0.sensitive) }
    }
}
