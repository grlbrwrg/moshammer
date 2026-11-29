/// What the settings editors do to a `Configuration`, as pure functions: who uses what, the
/// delete guards, duplicating, "new from preset", and renaming Zellij actions. The editors only
/// call these and save through the normal path, so unknown keys (`extra`) are never touched.
extension Configuration {
    /// The lists whose entries profiles refer to by id.
    public enum ItemKind: String, Sendable, CaseIterable {
        case keyBar, gestureMap, theme, menu

        public var noun: String {
            switch self {
            case .keyBar: "key bar"
            case .gestureMap: "gesture map"
            case .theme: "theme"
            case .menu: "menu"
            }
        }
    }

    public func ids(of kind: ItemKind) -> [String] {
        switch kind {
        case .keyBar: keyBars.map(\.id)
        case .gestureMap: gestureMaps.map(\.id)
        case .theme: themes.map(\.id)
        case .menu: menus.map(\.id)
        }
    }

    /// The profiles that refer to the item, in file order. For a menu these include the
    /// profiles without a `menu` when `id` is `default`: they show that menu.
    public func profiles(using kind: ItemKind, id: String) -> [Profile] {
        profiles.filter {
            switch kind {
            case .keyBar: $0.keyBar == id
            case .gestureMap: $0.gestures == id
            case .theme: $0.theme == id
            case .menu: menuID(for: $0) == id
            }
        }
    }

    /// Why the item cannot be deleted ("Used by Dev box, Pi."), or `nil` when it can.
    ///
    /// The menu with the id `default` can always be deleted: its hosts then show the built-in
    /// default menu again.
    public func deleteBlocker(_ kind: ItemKind, id: String) -> String? {
        if kind == .menu, id == Presets.defaultMenuID { return nil }
        let users = profiles(using: kind, id: id)
        guard !users.isEmpty else { return nil }
        return "Used by \(Self.list(users.map(\.name))). Give \(users.count == 1 ? "that host" : "those hosts") another \(kind.noun) first."
    }

    /// Removes the item unless a profile uses it. Returns whether it was removed.
    @discardableResult
    public mutating func delete(_ kind: ItemKind, id: String) -> Bool {
        guard deleteBlocker(kind, id: id) == nil else { return false }
        switch kind {
        case .keyBar: keyBars.removeAll { $0.id == id }
        case .gestureMap: gestureMaps.removeAll { $0.id == id }
        case .theme: themes.removeAll { $0.id == id }
        case .menu: menus.removeAll { $0.id == id }
        }
        return true
    }

    /// Appends a copy with a fresh id (`id-copy`, `id-copy-2`, …) and name. Returns the new id.
    @discardableResult
    public mutating func duplicate(_ kind: ItemKind, id: String) -> String? {
        let newID = Self.uniqueID("\(id)-copy", existing: ids(of: kind))
        switch kind {
        case .keyBar:
            guard var copy = keyBar(id: id) else { return nil }
            copy.id = newID
            copy.name += " copy"
            keyBars.append(copy)
        case .gestureMap:
            guard var copy = gestureMap(id: id) else { return nil }
            copy.id = newID
            copy.name += " copy"
            gestureMaps.append(copy)
        case .theme:
            guard var copy = theme(id: id) else { return nil }
            copy.id = newID
            copy.name += " copy"
            themes.append(copy)
        case .menu:
            guard var copy = menu(id: id) else { return nil }
            copy.id = newID
            copy.name += " copy"
            menus.append(copy)
        }
        return newID
    }

    /// Adds a preset key bar under a free id. The `[zellij_actions]` it uses and the config
    /// lacks are added from `Presets.zellijActions`, so the result validates.
    @discardableResult
    public mutating func addKeyBar(preset: KeyBar) -> String {
        var bar = preset
        bar.id = Self.uniqueID(preset.id, existing: keyBars.map(\.id))
        if bar.id != preset.id { bar.name = Self.uniqueID(preset.name, existing: keyBars.map(\.name), separator: " ") }
        keyBars.append(bar)
        addMissingZellijActions(for: bar.allActions)
        return bar.id
    }

    @discardableResult
    public mutating func addGestureMap(preset: GestureMap) -> String {
        var map = preset
        map.id = Self.uniqueID(preset.id, existing: gestureMaps.map(\.id))
        if map.id != preset.id { map.name = Self.uniqueID(preset.name, existing: gestureMaps.map(\.name), separator: " ") }
        gestureMaps.append(map)
        addMissingZellijActions(for: Array(map.actions.values))
        return map.id
    }

    @discardableResult
    public mutating func addTheme(preset: Theme) -> String {
        var theme = preset
        theme.id = Self.uniqueID(preset.id, existing: themes.map(\.id))
        if theme.id != preset.id { theme.name = Self.uniqueID(preset.name, existing: themes.map(\.name), separator: " ") }
        themes.append(theme)
        return theme.id
    }

    /// Adds a preset menu under a free id, with the `[zellij_actions]` its entries use.
    @discardableResult
    public mutating func addMenu(preset: TerminalMenu) -> String {
        var menu = preset
        menu.id = Self.uniqueID(preset.id, existing: menus.map(\.id))
        if menu.id != preset.id { menu.name = Self.uniqueID(preset.name, existing: menus.map(\.name), separator: " ") }
        menus.append(menu)
        addMissingZellijActions(for: menu.allActions)
        return menu.id
    }

    private mutating func addMissingZellijActions(for actions: [Action]) {
        for action in actions.flatMap(\.flattened) {
            if case .zellij(let name) = action.kind, zellijActions[name] == nil, let preset = Presets.zellijActions[name] {
                zellijActions[name] = preset
            }
        }
    }

    // MARK: Zellij actions

    /// Where `{ zellij = "name" }` is used: "key bar “Claude Code + Zellij”", "gesture map
    /// “Default”", "scrolling of “Dev box”". Each place once.
    public func zellijActionUsers(_ name: String) -> [String] {
        func uses(_ actions: [Action]) -> Bool {
            actions.flatMap(\.flattened).contains { $0.kind == .zellij(name) }
        }
        var users: [String] = []
        for bar in keyBars where uses(bar.allActions) { users.append("key bar “\(bar.name)”") }
        for map in gestureMaps where uses(Array(map.actions.values)) { users.append("gesture map “\(map.name)”") }
        for menu in menus where uses(menu.allActions) { users.append("menu “\(menu.name)”") }
        for profile in profiles where uses([profile.scroll.up, profile.scroll.down].compactMap { $0 }) {
            users.append("scrolling of “\(profile.name)”")
        }
        return users
    }

    /// For a host that does not start Zellij: which of its key bar, gestures and scroll
    /// keys send Zellij's key bindings, and what to choose instead. `nil` when the host
    /// starts Zellij or sends none of them.
    ///
    /// A new host gets the Zellij key bar and gestures. In a plain shell or another program
    /// their key sequences (Ctrl t, h, Ctrl t …) are typed keys.
    public func plainShellHint(for profile: Profile) -> String? {
        guard !profile.startupCommand.lowercased().contains("zellij") else { return nil }
        func sendsZellij(_ actions: [Action]) -> Bool {
            actions.flatMap(\.flattened).contains { if case .zellij = $0.kind { true } else { false } }
        }
        var users: [String] = []
        if let bar = keyBar(id: profile.keyBar), sendsZellij(bar.allActions) { users.append("key bar “\(bar.name)”") }
        if let map = gestureMap(id: profile.gestures), sendsZellij(Array(map.actions.values)) {
            users.append("gestures “\(map.name)”")
        }
        if sendsZellij([profile.scroll.up, profile.scroll.down].compactMap { $0 }) { users.append("scrolling") }
        guard !users.isEmpty else { return nil }
        return "This host does not start Zellij, but its \(Self.list(users)) \(users.count == 1 ? "sends" : "send") "
            + "Zellij's keys, which a shell takes as typed keys. Under Settings, “New from preset” has the key bar "
            + "“\(Presets.plainShellKeyBar.name)” and the gestures “\(Presets.sessionsOnlyGestureMap.name)” without them."
    }

    /// Why the Zellij action cannot be deleted, or `nil` when nothing uses it.
    public func zellijDeleteBlocker(_ name: String) -> String? {
        let users = zellijActionUsers(name)
        return users.isEmpty ? nil : "Used by \(Self.list(users)). Change those first."
    }

    @discardableResult
    public mutating func deleteZellijAction(_ name: String) -> Bool {
        guard zellijDeleteBlocker(name) == nil, zellijActions[name] != nil else { return false }
        zellijActions[name] = nil
        return true
    }

    /// Renames a Zellij action and every reference to it. `false` (and no change) when `old`
    /// does not exist, or `new` is taken or not a valid name.
    @discardableResult
    public mutating func renameZellijAction(_ old: String, to new: String) -> Bool {
        guard old != new else { return zellijActions[old] != nil }
        guard let action = zellijActions[old], zellijActions[new] == nil, Self.isValidID(new) else { return false }
        zellijActions[old] = nil
        zellijActions[new] = action
        let renames = [old: new]
        for i in keyBars.indices {
            for j in keyBars[i].pages.indices {
                for k in keyBars[i].pages[j].buttons.indices {
                    keyBars[i].pages[j].buttons[k].action = keyBars[i].pages[j].buttons[k].action.renamingZellij(renames)
                }
            }
        }
        for i in gestureMaps.indices {
            gestureMaps[i].actions = gestureMaps[i].actions.mapValues { $0.renamingZellij(renames) }
        }
        for i in profiles.indices {
            profiles[i].scroll.up = profiles[i].scroll.up?.renamingZellij(renames)
            profiles[i].scroll.down = profiles[i].scroll.down?.renamingZellij(renames)
        }
        for i in menus.indices { menus[i].mapActions { $0.renamingZellij(renames) } }
        return true
    }

    // MARK: Names

    /// Whether `id` may be used as an id or a Zellij action name (letters, digits, `-`, `_`).
    public static func isUsableID(_ id: String) -> Bool { isValidID(id) }

    /// `base`, or `base-2`, `base-3`, … when taken.
    public static func uniqueID(_ base: String, existing: [String], separator: String = "-") -> String {
        if !existing.contains(base) { return base }
        var n = 2
        while existing.contains("\(base)\(separator)\(n)") { n += 1 }
        return "\(base)\(separator)\(n)"
    }

    /// An id made from a display name: lowercase letters and digits, everything else `-`.
    public static func slug(_ name: String, fallback: String) -> String {
        var out = ""
        for scalar in name.unicodeScalars {
            if (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9") || scalar == "_" {
                out.unicodeScalars.append(scalar)
            } else if scalar >= "A" && scalar <= "Z" {
                out.unicodeScalars.append(Unicode.Scalar(scalar.value + 32)!)
            } else if !out.isEmpty, !out.hasSuffix("-") {
                out += "-"
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? fallback : out
    }

    private static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: ""
        case 1: names[0]
        case 2: "\(names[0]) and \(names[1])"
        default: names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        }
    }
}

/// Reordering as SwiftUI's `onMove` reports it: the offsets of the moved rows and the offset
/// (before the move) they are inserted in front of.
public enum ListMove {
    public static func move<T>(_ items: inout [T], fromOffsets source: [Int], toOffset destination: Int) {
        let offsets = Set(source.filter { items.indices.contains($0) })
        guard !offsets.isEmpty else { return }
        let destination = min(max(destination, 0), items.count)
        let moved = offsets.sorted().map { items[$0] }
        let before = offsets.filter { $0 < destination }.count
        var rest: [T] = []
        rest.reserveCapacity(items.count)
        for (index, item) in items.enumerated() where !offsets.contains(index) { rest.append(item) }
        rest.insert(contentsOf: moved, at: destination - before)
        items = rest
    }
}

extension KeyBar {
    /// Moves buttons within one page (drag reorder).
    public mutating func moveButtons(inPage page: Int, fromOffsets source: [Int], toOffset destination: Int) {
        guard pages.indices.contains(page) else { return }
        ListMove.move(&pages[page].buttons, fromOffsets: source, toOffset: destination)
    }

    /// Moves one button to another page (or another place on its page). `toIndex` is the
    /// position in the target page after the button was taken out; out-of-range appends.
    public mutating func moveButton(fromPage: Int, index: Int, toPage: Int, toIndex: Int? = nil) {
        guard pages.indices.contains(fromPage), pages.indices.contains(toPage),
              pages[fromPage].buttons.indices.contains(index)
        else { return }
        let button = pages[fromPage].buttons.remove(at: index)
        let count = pages[toPage].buttons.count
        pages[toPage].buttons.insert(button, at: min(max(toIndex ?? count, 0), count))
    }

    public mutating func movePages(fromOffsets source: [Int], toOffset destination: Int) {
        ListMove.move(&pages, fromOffsets: source, toOffset: destination)
    }

    /// Appends an empty page named "Page n". Returns its index.
    @discardableResult
    public mutating func addPage() -> Int {
        pages.append(KeyBarPage(name: "Page \(pages.count + 1)", buttons: []))
        return pages.count - 1
    }

    public mutating func removePage(at index: Int) {
        guard pages.indices.contains(index) else { return }
        pages.remove(at: index)
    }

    /// Appends a button to a page. Returns its index, or `nil` for a page that does not exist.
    @discardableResult
    public mutating func addButton(_ button: KeyBarButton, toPage page: Int) -> Int? {
        guard pages.indices.contains(page) else { return nil }
        pages[page].buttons.append(button)
        return pages[page].buttons.count - 1
    }

    public mutating func removeButtons(inPage page: Int, atOffsets offsets: [Int]) {
        guard pages.indices.contains(page) else { return }
        for index in Set(offsets).sorted(by: >) where pages[page].buttons.indices.contains(index) {
            pages[page].buttons.remove(at: index)
        }
    }
}

/// Where an item is in a menu: at the top level, or inside the submenu at `index`.
public struct MenuItemPath: Sendable, Hashable {
    /// Position at the top level (of the item, or of the submenu that holds it).
    public var index: Int
    /// Position inside that submenu; `nil` for a top-level item.
    public var child: Int?

    public init(_ index: Int, child: Int? = nil) {
        self.index = index
        self.child = child
    }
}

/// What the menu editor does to its draft (ADR 0018). `submenu` is the top-level index of a
/// submenu, `nil` for the menu's own list.
extension TerminalMenu {
    /// The items of the menu itself (`nil`) or of the submenu at that index.
    public func items(in submenu: Int?) -> [MenuItem] {
        guard let submenu else { return items }
        return items.indices.contains(submenu) ? items[submenu].children : []
    }

    private mutating func edit(_ submenu: Int?, _ body: (inout [MenuItem]) -> Void) {
        guard let submenu else {
            body(&items)
            return
        }
        guard items.indices.contains(submenu), case .submenu(let label, let symbol, var children) = items[submenu].kind
        else { return }
        body(&children)
        items[submenu].kind = .submenu(label: label, symbol: symbol, items: children)
    }

    public func item(at path: MenuItemPath) -> MenuItem? {
        let list = items(in: path.child == nil ? nil : path.index)
        let position = path.child ?? path.index
        return list.indices.contains(position) ? list[position] : nil
    }

    /// Replaces the item at `path`. Nothing happens for a path that does not exist.
    public mutating func setItem(_ item: MenuItem, at path: MenuItemPath) {
        edit(path.child == nil ? nil : path.index) { list in
            let position = path.child ?? path.index
            if list.indices.contains(position) { list[position] = item }
        }
    }

    /// Appends an item. Returns its path, or `nil` when `submenu` is not a submenu or the
    /// item is a submenu itself (menus are one level deep).
    @discardableResult
    public mutating func addItem(_ item: MenuItem, to submenu: Int? = nil) -> MenuItemPath? {
        guard let submenu else {
            items.append(item)
            return MenuItemPath(items.count - 1)
        }
        guard items.indices.contains(submenu), items[submenu].isSubmenu, !item.isSubmenu else { return nil }
        edit(submenu) { $0.append(item) }
        return MenuItemPath(submenu, child: items[submenu].children.count - 1)
    }

    /// Appends an empty submenu with a free name ("Submenu", "Submenu 2", …). Returns its index.
    @discardableResult
    public mutating func addSubmenu() -> Int {
        let name = Configuration.uniqueID("Submenu", existing: items.filter(\.isSubmenu).map(\.label), separator: " ")
        items.append(.submenu(name, []))
        return items.count - 1
    }

    public mutating func removeItems(in submenu: Int? = nil, atOffsets offsets: [Int]) {
        edit(submenu) { list in
            for index in Set(offsets).sorted(by: >) where list.indices.contains(index) { list.remove(at: index) }
        }
    }

    /// Drag reorder within the menu or within one submenu.
    public mutating func moveItems(in submenu: Int? = nil, fromOffsets source: [Int], toOffset destination: Int) {
        edit(submenu) { ListMove.move(&$0, fromOffsets: source, toOffset: destination) }
    }

    /// Moves an item into the submenu at `target` (appended), or out to the end of the top
    /// level (`nil`). A submenu cannot be moved into a submenu. Returns whether it moved.
    @discardableResult
    public mutating func moveItem(at path: MenuItemPath, toSubmenu target: Int?) -> Bool {
        guard let item = item(at: path) else { return false }
        let source = path.child == nil ? nil : path.index
        guard source != target else { return false }
        if let target {
            guard items.indices.contains(target), items[target].isSubmenu, !item.isSubmenu else { return false }
        }
        if let child = path.child {
            removeItems(in: path.index, atOffsets: [child])
            if let target { addItem(item, to: target) } else { items.append(item) }
        } else {
            // Taking a top-level item out shifts the submenus behind it.
            guard let target else { return false }
            items.remove(at: path.index)
            addItem(item, to: target > path.index ? target - 1 : target)
        }
        return true
    }

    /// The top-level submenus, for "Move to …".
    public var submenus: [(index: Int, label: String)] {
        items.enumerated().compactMap { $1.isSubmenu ? ($0, $1.label) : nil }
    }
}
