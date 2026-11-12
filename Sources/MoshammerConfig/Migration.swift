/// One schema step: rewrites a document of version `from` into version `from + 1`.
///
/// Steps work on the raw document, so unknown keys pass through untouched unless a step moves them.
/// The runner sets `schema_version` after each step; a step need not do it.
public struct Migration: Sendable {
    public var from: Int
    public var summary: String
    public var apply: @Sendable (inout TOMLTable) throws -> Void

    public init(from: Int, summary: String, apply: @escaping @Sendable (inout TOMLTable) throws -> Void) {
        self.from = from
        self.summary = summary
        self.apply = apply
    }
}

/// Ordered migration steps up to `currentVersion`.
///
/// To make a breaking schema change: bump `Configuration.schemaVersion`, add a `Migration` from
/// the old version to `MigrationRegistry.standard`, and add a test with a fixture of the old format.
public struct MigrationRegistry: Sendable {
    public var currentVersion: Int
    public var steps: [Migration]

    public init(currentVersion: Int, steps: [Migration]) {
        self.currentVersion = currentVersion
        self.steps = steps
    }

    /// Schema v1 is the first version; there is nothing to migrate yet.
    public static let standard = MigrationRegistry(currentVersion: Configuration.schemaVersion, steps: [])

    /// Runs the steps from `version` up to `currentVersion`, in order.
    /// - Returns: the versions that were applied, e.g. `[0]` for one step 0 → 1.
    public func migrate(_ doc: inout TOMLTable, from version: Int) throws(ConfigError) -> [Int] {
        if version > currentVersion {
            throw .unsupportedSchemaVersion(found: version, supported: currentVersion)
        }
        var applied: [Int] = []
        var v = version
        while v < currentVersion {
            guard let step = steps.first(where: { $0.from == v }) else {
                throw .migrationFailed(from: v, message: "no migration from schema version \(v) to \(v + 1)")
            }
            do {
                try step.apply(&doc)
            } catch {
                throw .migrationFailed(from: v, message: "\(step.summary): \(error)")
            }
            v += 1
            doc["schema_version"] = .integer(Int64(v))
            applied.append(v - 1)
        }
        return applied
    }
}
