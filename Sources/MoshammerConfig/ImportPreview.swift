/// What can be exported as a `.toml` file.
public enum ExportItem: Sendable, Equatable, Hashable {
    case wholeConfig
    case keyBar(String)
    case gestureMap(String)
    case theme(String)
    case menu(String)

    /// `moshammer-config.toml`, `moshammer-keybar-<id>.toml`, …
    public var fileName: String {
        switch self {
        case .wholeConfig: "moshammer-config.toml"
        case .keyBar(let id): "moshammer-keybar-\(id).toml"
        case .gestureMap(let id): "moshammer-gestures-\(id).toml"
        case .theme(let id): "moshammer-theme-\(id).toml"
        case .menu(let id): "moshammer-menu-\(id).toml"
        }
    }

    /// The TOML text, or `nil` when the item does not exist.
    public func text(in configuration: Configuration) -> String? {
        switch self {
        case .wholeConfig: configuration.exportTOML()
        case .keyBar(let id): configuration.exportKeyBar(id: id)
        case .gestureMap(let id): configuration.exportGestureMap(id: id)
        case .theme(let id): configuration.exportTheme(id: id)
        case .menu(let id): configuration.exportMenu(id: id)
        }
    }
}

/// What importing a text would do, before anything is saved.
public struct ImportPreview: Sendable, Equatable {
    /// The merged configuration and the per-item outcomes under the chosen policy.
    public var result: ImportResult
    /// The text is a whole config (it has `[app]` or profiles), so "replace everything" makes sense.
    public var isWholeConfig: Bool

    public struct Line: Sendable, Equatable, Identifiable {
        public var id: String { "\(kind.rawValue)/\(name)" }
        public var kind: ImportChange.Kind
        public var name: String
        public var outcome: ImportChange.Outcome

        /// "Key bar", "Theme", …
        public var kindTitle: String {
            switch kind {
            case .profile: "Host"
            case .keyBar: "Key bar"
            case .gestureMap: "Gesture map"
            case .theme: "Theme"
            case .menu: "Menu"
            case .zellijAction: "Zellij action"
            }
        }

        /// "new", "already there (identical)", "added as dracula-2", …
        public var outcomeText: String {
            switch outcome {
            case .added: "new"
            case .identical: "already there (identical)"
            case .renamed(let to): "exists; added as \(to)"
            case .replaced: "exists; replaced"
            case .skipped: "exists; kept yours"
            }
        }

        public var isCollision: Bool {
            switch outcome {
            case .renamed, .replaced, .skipped: true
            case .added, .identical: false
            }
        }
    }

    public var lines: [Line] {
        result.changes.map { Line(kind: $0.kind, name: $0.id, outcome: $0.outcome) }
    }

    /// Items whose id exists with different content. The policy decides what happens to them.
    public var collisionCount: Int { lines.filter(\.isCollision).count }

    /// Items that change the configuration (everything but identical and skipped ones).
    public var changeCount: Int {
        lines.filter {
            switch $0.outcome {
            case .added, .renamed, .replaced: true
            case .identical, .skipped: false
            }
        }.count
    }

    /// "3 new, 1 renamed, 2 identical": counts per outcome, in that order, zeroes left out.
    public var summary: String {
        var added = 0, renamed = 0, replaced = 0, skipped = 0, identical = 0
        for line in lines {
            switch line.outcome {
            case .added: added += 1
            case .renamed: renamed += 1
            case .replaced: replaced += 1
            case .skipped: skipped += 1
            case .identical: identical += 1
            }
        }
        let parts = [(added, "new"), (renamed, "renamed"), (replaced, "replaced"), (skipped, "skipped"),
                     (identical, "identical")]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        return parts.isEmpty ? "Nothing to import" : parts.joined(separator: ", ")
    }
}

extension Configuration {
    /// Works out what importing `text` would do under `policy`. Nothing is changed; the caller
    /// saves `preview.result.configuration` to go ahead. Throws the same errors as `importing`.
    public func previewImport(_ text: String, policy: IDCollisionPolicy = .rename,
                              knownKeyIDs: Set<String>? = nil) throws(ConfigError) -> ImportPreview {
        let result = try importing(text, policy: policy, knownKeyIDs: knownKeyIDs)
        return ImportPreview(result: result, isWholeConfig: Self.looksLikeWholeConfig(text))
    }

    /// A whole config has `[app]` or `[[profiles]]`; exported snippets have neither.
    public static func looksLikeWholeConfig(_ text: String) -> Bool {
        guard let doc = try? ConfigCodec.parse(text) else { return false }
        return doc["app"] != nil || doc["profiles"] != nil
    }

    /// "Replace everything": `text` as a complete, valid config (decoded and validated like the
    /// file itself, `schema_version` required). Saving it keeps the old file as `.bak`.
    public static func replacement(from text: String, knownKeyIDs: Set<String>? = nil) throws(ConfigError) -> LoadedConfig {
        try ConfigCodec.decode(text, knownKeyIDs: knownKeyIDs)
    }
}
