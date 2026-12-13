import Foundation

/// The rules for exporting a private key (ADR 0030): the passphrase it is encrypted with,
/// and the name of the file.
public enum KeyExportPassphrase {
    public static let minimumLength = 8

    public enum Problem: Equatable, Sendable {
        /// Fewer than `minimumLength` characters.
        case tooShort
        /// The two entries differ.
        case mismatch
    }

    /// What keeps `passphrase` (typed twice) from being used, or `nil`.
    public static func problem(_ passphrase: String, confirmation: String) -> Problem? {
        if passphrase.count < minimumLength { return .tooShort }
        if passphrase != confirmation { return .mismatch }
        return nil
    }

    /// `id_ed25519_<name>` or `id_ecdsa_<name>`, as ssh-keygen names keys: the name reduced to
    /// ASCII letters, digits, `.`, `_` and `-`, at most 40 characters; without a usable name
    /// just `id_ed25519`.
    public static func fileName(type: SSHKeyType, name: String) -> String {
        let base = type == .ed25519 ? "id_ed25519" : "id_ecdsa"
        var slug = ""
        for character in name {
            let allowed = character.isASCII && (character.isLetter || character.isNumber || "._-".contains(character))
            if allowed {
                slug.append(character)
            } else if !slug.hasSuffix("-") {
                slug.append("-")
            }
        }
        let trimmed = String(slug.prefix(40)).trimmingCharacters(in: ["-", "."])
        return trimmed.isEmpty ? base : "\(base)_\(trimmed)"
    }
}
