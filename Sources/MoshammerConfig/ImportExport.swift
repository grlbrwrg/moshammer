/// What to do when an imported item has the same id as an existing one with different content.
/// Items whose content is identical are never duplicated.
public enum IDCollisionPolicy: Sendable, Equatable {
    /// Import under a new id (`id-2`, `id-3`, …) and update references inside the import.
    case rename
    /// Overwrite the existing item.
    case replace
    /// Keep the existing item; references inside the import then point to it.
    case skip
}

public struct ImportChange: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case profile, keyBar = "keybar", gestureMap = "gesture_map", theme, menu, zellijAction = "zellij_action"
    }

    public enum Outcome: Sendable, Equatable {
        case added
        /// Same id and same content already present.
        case identical
        case renamed(to: String)
        case replaced
        case skipped
    }

    public var kind: Kind
    public var id: String
    public var outcome: Outcome
}

public struct ImportResult: Sendable, Equatable {
    public var configuration: Configuration
    public var changes: [ImportChange]
    /// Warnings from the imported text, e.g. unknown keys (which are kept).
    public var warnings: [ConfigIssue]
}

extension Configuration {
    // MARK: Export

    /// The whole config as canonical TOML (same as `ConfigCodec.encode`).
    public func exportTOML() -> String { ConfigCodec.encode(self) }

    /// One key bar as a standalone snippet, with the `[zellij_actions]` it uses.
    public func exportKeyBar(id: String) -> String? {
        guard let bar = keyBar(id: id) else { return nil }
        return snippet(Configuration(keyBars: [bar], zellijActions: zellijSubset(for: bar.allActions)))
    }

    /// One theme as a standalone snippet.
    public func exportTheme(id: String) -> String? {
        guard let theme = theme(id: id) else { return nil }
        return snippet(Configuration(themes: [theme]))
    }

    /// One gesture map as a standalone snippet, with the `[zellij_actions]` it uses.
    public func exportGestureMap(id: String) -> String? {
        guard let map = gestureMap(id: id) else { return nil }
        return snippet(Configuration(gestureMaps: [map], zellijActions: zellijSubset(for: Array(map.actions.values))))
    }

    /// One terminal menu as a standalone snippet, with the `[zellij_actions]` its entries use.
    public func exportMenu(id: String) -> String? {
        guard let menu = menu(id: id) else { return nil }
        return snippet(Configuration(menus: [menu], zellijActions: zellijSubset(for: menu.allActions)))
    }

    private func zellijSubset(for actions: [Action]) -> [String: Action] {
        var names = Set<String>()
        for a in actions.flatMap(\.flattened) {
            if case .zellij(let n) = a.kind { names.insert(n) }
        }
        return zellijActions.filter { names.contains($0.key) }
    }

    /// A snippet has `schema_version` but no `[app]` table.
    private func snippet(_ c: Configuration) -> String {
        var t = c.toTOML()
        t["app"] = nil
        return Configuration.emitter.emit(t)
    }

    // MARK: Import

    /// Merges a snippet or a whole exported config into this one. `[app]` and unknown top-level
    /// keys of the import are ignored. The merged result must validate, otherwise nothing changes
    /// and `.invalid` is thrown.
    public func importing(_ text: String, policy: IDCollisionPolicy = .rename, knownKeyIDs: Set<String>? = nil,
                          migrations: MigrationRegistry = .standard) throws(ConfigError) -> ImportResult {
        let loaded = try ConfigCodec.decode(text, knownKeyIDs: nil, migrations: migrations, isSnippet: true)
        var incoming = loaded.configuration
        var result = self
        var changes: [ImportChange] = []

        // Zellij actions first: other items reference them by name.
        var zellijRenames: [String: String] = [:]
        for name in incoming.zellijActions.keys.sorted() {
            let action = incoming.zellijActions[name]!
            let outcome = Self.merge(id: name, item: action, existing: result.zellijActions[name], policy: policy,
                                     taken: Set(result.zellijActions.keys))
            switch outcome {
            case .added, .replaced: result.zellijActions[name] = action
            case .renamed(let new): result.zellijActions[new] = action; zellijRenames[name] = new
            case .identical, .skipped: break
            }
            changes.append(ImportChange(kind: .zellijAction, id: name, outcome: outcome))
        }
        if !zellijRenames.isEmpty {
            for i in incoming.keyBars.indices {
                for j in incoming.keyBars[i].pages.indices {
                    for k in incoming.keyBars[i].pages[j].buttons.indices {
                        incoming.keyBars[i].pages[j].buttons[k].action =
                            incoming.keyBars[i].pages[j].buttons[k].action.renamingZellij(zellijRenames)
                    }
                }
            }
            for i in incoming.gestureMaps.indices {
                incoming.gestureMaps[i].actions = incoming.gestureMaps[i].actions.mapValues { $0.renamingZellij(zellijRenames) }
            }
            for i in incoming.profiles.indices {
                incoming.profiles[i].scroll.up = incoming.profiles[i].scroll.up?.renamingZellij(zellijRenames)
                incoming.profiles[i].scroll.down = incoming.profiles[i].scroll.down?.renamingZellij(zellijRenames)
            }
            for i in incoming.menus.indices { incoming.menus[i].mapActions { $0.renamingZellij(zellijRenames) } }
        }

        let themeRenames = Self.mergeList(incoming.themes, into: &result.themes, kind: .theme, policy: policy, changes: &changes)
        let barRenames = Self.mergeList(incoming.keyBars, into: &result.keyBars, kind: .keyBar, policy: policy, changes: &changes)
        let mapRenames = Self.mergeList(incoming.gestureMaps, into: &result.gestureMaps, kind: .gestureMap, policy: policy,
                                        changes: &changes)
        let menuRenames = Self.mergeList(incoming.menus, into: &result.menus, kind: .menu, policy: policy, changes: &changes)
        for i in incoming.profiles.indices {
            // A host without `menu` came with the import's own `default` menu: it keeps it.
            let menu = incoming.profiles[i].menu ?? Presets.defaultMenuID
            if let renamed = menuRenames[menu] { incoming.profiles[i].menu = renamed }
            incoming.profiles[i].theme = themeRenames[incoming.profiles[i].theme] ?? incoming.profiles[i].theme
            incoming.profiles[i].keyBar = barRenames[incoming.profiles[i].keyBar] ?? incoming.profiles[i].keyBar
            incoming.profiles[i].gestures = mapRenames[incoming.profiles[i].gestures] ?? incoming.profiles[i].gestures
        }
        _ = Self.mergeList(incoming.profiles, into: &result.profiles, kind: .profile, policy: policy, changes: &changes)

        let issues = ConfigCodec.dedupe(result.validate(knownKeyIDs: knownKeyIDs))
        if issues.contains(where: { $0.severity == .error }) { throw .invalid(issues) }
        return ImportResult(configuration: result, changes: changes, warnings: loaded.warnings)
    }

    private static func merge<T: Equatable>(id: String, item: T, existing: T?, policy: IDCollisionPolicy,
                                            taken: Set<String>) -> ImportChange.Outcome {
        guard let existing else { return .added }
        if existing == item { return .identical }
        switch policy {
        case .replace: return .replaced
        case .skip: return .skipped
        case .rename:
            var n = 2
            while taken.contains("\(id)-\(n)") { n += 1 }
            return .renamed(to: "\(id)-\(n)")
        }
    }

    /// Merges items with ids; returns old → new id for renamed items.
    private static func mergeList<T: Identifiable & Equatable>(
        _ items: [T], into list: inout [T], kind: ImportChange.Kind, policy: IDCollisionPolicy,
        changes: inout [ImportChange]
    ) -> [String: String] where T.ID == String, T: IDSettable {
        var renames: [String: String] = [:]
        for item in items {
            let index = list.firstIndex { $0.id == item.id }
            let outcome = merge(id: item.id, item: item, existing: index.map { list[$0] }, policy: policy,
                                taken: Set(list.map(\.id)))
            switch outcome {
            case .added: list.append(item)
            case .replaced: list[index!] = item
            case .renamed(let new):
                var copy = item
                copy.id = new
                list.append(copy)
                renames[item.id] = new
            case .identical, .skipped: break
            }
            changes.append(ImportChange(kind: kind, id: item.id, outcome: outcome))
        }
        return renames
    }
}

protocol IDSettable {
    var id: String { get set }
}

extension Profile: IDSettable {}
extension KeyBar: IDSettable {}
extension GestureMap: IDSettable {}
extension Theme: IDSettable {}
extension TerminalMenu: IDSettable {}
