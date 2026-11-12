import MoshammerConfig

/// Ids and names for profiles created in the app. Profile ids allow letters, digits, `-` and
/// `_` only (docs/config.md) and double as the default Zellij session name.
public enum ProfileNaming {
    /// `text` reduced to a valid id: other characters become `-`, runs collapse, edges are
    /// trimmed. Empty results fall back to `fallback`.
    public static func slug(_ text: String, fallback: String = "host") -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            let ok =
                (scalar >= "a" && scalar <= "z") || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "0" && scalar <= "9") || scalar == "_"
            if ok {
                out.unicodeScalars.append(scalar)
            } else if !out.isEmpty, !out.hasSuffix("-") {
                out.append("-")
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? fallback : out.lowercased()
    }

    /// `base`, or `base-2`, `base-3`, … if taken.
    public static func uniqueID(_ base: String, existing: some Sequence<String>) -> String {
        let taken = Set(existing)
        if !taken.contains(base) { return base }
        var n = 2
        while taken.contains("\(base)-\(n)") { n += 1 }
        return "\(base)-\(n)"
    }

    /// A copy of `profile` with a fresh id and name. A startup command that was the default for
    /// the old id becomes the default for the new one; a custom command is kept.
    public static func duplicate(_ profile: Profile, in configuration: Configuration) -> Profile {
        var copy = profile
        copy.id = uniqueID("\(profile.id)-copy", existing: configuration.profiles.map(\.id))
        copy.name = "\(profile.name) copy"
        if profile.startupCommand == Profile.defaultStartupCommand(id: profile.id) {
            copy.startupCommand = Profile.defaultStartupCommand(id: copy.id)
        }
        return copy
    }
}
