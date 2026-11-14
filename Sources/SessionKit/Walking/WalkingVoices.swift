/// Which voice reads which agent (ADR 0023): `app.walking_voices` in the config maps a
/// Zellij tab (`<session>/<tab>`) or a whole session (`<session>`) to a voice of the
/// device.
public enum WalkingVoices {
    public static func key(session: String, tab: String) -> String {
        session + "/" + tab
    }

    /// The tab's entry, else the session's, else `nil` (the default voice). Entries
    /// without a voice count as missing.
    public static func voice(session: String, tab: String, in assignments: [String: String]) -> String? {
        for key in [key(session: session, tab: tab), session] {
            if let voice = assignments[key], !voice.isEmpty { return voice }
        }
        return nil
    }
}
