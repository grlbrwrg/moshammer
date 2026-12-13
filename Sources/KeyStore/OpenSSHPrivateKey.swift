import Crypto
import _CryptoExtras
import Foundation

/// Reader/writer for the OpenSSH private key format (`openssh-key-v1`, OpenSSH PROTOCOL.key).
///
/// File layout (after base64 inside the PEM armor):
///
///     "openssh-key-v1\0"
///     string ciphername        none | aes256-ctr | aes256-gcm@openssh.com
///     string kdfname           none | bcrypt
///     string kdfoptions        bcrypt: string salt, uint32 rounds
///     uint32 number of keys    (only 1 supported)
///     string public key blob
///     string private section   (encrypted unless cipher is none)
///     [16-byte GCM tag]        aes256-gcm@openssh.com only, after the string
///
/// Private section: uint32 checkint, uint32 checkint, key, string comment, padding 1, 2, 3, ….
///   ssh-ed25519:          string pubkey(32), string seed‖pubkey(64)
///   ecdsa-sha2-nistp256:  string "nistp256", string Q(65), mpint d
public enum OpenSSHPrivateKey {
    static let beginMarker = "-----BEGIN OPENSSH PRIVATE KEY-----"
    static let endMarker = "-----END OPENSSH PRIVATE KEY-----"
    static let authMagic = Array("openssh-key-v1".utf8) + [0]

    /// Highest bcrypt round count accepted (OpenSSH's default is 16; `ssh-keygen -a 100`
    /// is common). Guards against files crafted to stall the device.
    public static let maximumBcryptRounds: UInt32 = 10_000

    // MARK: Parsing

    /// Whether `text` looks like an OpenSSH private key (cheap check, no decoding).
    public static func isOpenSSHPrivateKey(_ text: String) -> Bool {
        text.contains(beginMarker)
    }

    /// Whether the key file is passphrase-protected. Throws for anything that is not a
    /// structurally valid `openssh-key-v1` header.
    public static func isEncrypted(_ text: String) throws -> Bool {
        var reader = try SSHReader(decodeArmor(text))
        return try readHeader(&reader).cipher != "none"
    }

    /// Parses (and if needed decrypts) a single-key OpenSSH private key file.
    ///
    /// - Parameter passphrase: required when the file is encrypted; ignored otherwise.
    /// - Throws: `OpenSSHKeyError`.
    public static func parse(_ text: String, passphrase: String? = nil) throws -> SSHPrivateKey {
        var reader = try SSHReader(decodeArmor(text))
        let header = try readHeader(&reader)
        guard header.keyCount == 1 else {
            throw header.keyCount == 0 ? OpenSSHKeyError.malformed("no keys in file") : OpenSSHKeyError.multipleKeys(Int(header.keyCount))
        }
        let publicBlob = try reader.readString()
        // Reject unsupported key types before asking for (or using) the passphrase.
        var publicReader = SSHReader(publicBlob)
        let publicType = try publicReader.readUTF8String()
        guard SSHPublicKeyAlgorithm(rawValue: publicType) != nil else {
            throw SSHPublicKey.unsupported(publicType)
        }
        let publicKey = try SSHPublicKey(blob: Data(publicBlob))

        let encrypted = try reader.readString()
        var plaintext: [UInt8]
        switch header.cipher {
        case "none":
            guard header.kdf == "none", reader.isAtEnd else { throw OpenSSHKeyError.malformed("unexpected data") }
            plaintext = encrypted
        case "aes256-ctr", "aes256-gcm@openssh.com":
            guard let passphrase else { throw OpenSSHKeyError.passphraseRequired }
            plaintext = try decrypt(encrypted, trailing: reader.readRemaining(), header: header, passphrase: passphrase)
        default:
            throw OpenSSHKeyError.unsupportedCipher(header.cipher)
        }

        var section = SSHReader(plaintext)
        secureZero(&plaintext)
        defer { section.wipe() }
        let check1 = try section.readUInt32()
        let check2 = try section.readUInt32()
        guard check1 == check2 else {
            throw header.cipher == "none" ? OpenSSHKeyError.malformed("check integers differ") : OpenSSHKeyError.wrongPassphrase
        }

        let key = try readPrivateKey(&section, expectedPublicKey: publicKey)

        // Padding must be 1, 2, 3, … (PROTOCOL.key); anything else indicates corruption.
        let padding = section.readRemaining()
        for (index, byte) in padding.enumerated() where byte != UInt8(truncatingIfNeeded: index + 1) {
            throw OpenSSHKeyError.malformed("invalid padding")
        }
        return key
    }

    struct Header {
        var cipher: String
        var kdf: String
        var kdfOptions: [UInt8]
        var keyCount: UInt32
    }

    static func readHeader(_ reader: inout SSHReader) throws -> Header {
        guard (try? reader.readBytes(authMagic.count)) == authMagic else {
            throw OpenSSHKeyError.notOpenSSHPrivateKey
        }
        let cipher = try reader.readUTF8String()
        let kdf = try reader.readUTF8String()
        let options = try reader.readString()
        let count = try reader.readUInt32()
        switch (cipher, kdf) {
        case ("none", "none"): break
        case ("none", _): throw OpenSSHKeyError.malformed("KDF set without cipher")
        case (_, "bcrypt"): break
        case (_, "none"): throw OpenSSHKeyError.malformed("cipher set without KDF")
        default: throw OpenSSHKeyError.unsupportedKDF(kdf)
        }
        return Header(cipher: cipher, kdf: kdf, kdfOptions: options, keyCount: count)
    }

    static func decodeArmor(_ text: String) throws -> [UInt8] {
        guard let begin = text.range(of: beginMarker),
              let end = text.range(of: endMarker, range: begin.upperBound..<text.endIndex)
        else { throw OpenSSHKeyError.notOpenSSHPrivateKey }
        let body = text[begin.upperBound..<end.lowerBound].filter { !$0.isWhitespace }
        guard let data = Data(base64Encoded: String(body)) else {
            throw OpenSSHKeyError.malformed("invalid base64")
        }
        return Array(data)
    }

    static func decrypt(_ ciphertext: [UInt8], trailing: [UInt8], header: Header, passphrase: String) throws -> [UInt8] {
        guard header.kdf == "bcrypt" else { throw OpenSSHKeyError.unsupportedKDF(header.kdf) }
        var options = SSHReader(header.kdfOptions)
        let salt = try options.readString()
        let rounds = try options.readUInt32()
        guard options.isAtEnd, !salt.isEmpty, rounds >= 1 else {
            throw OpenSSHKeyError.malformed("invalid bcrypt options")
        }
        guard rounds <= maximumBcryptRounds else { throw OpenSSHKeyError.kdfRoundsTooHigh(rounds) }

        let isGCM = header.cipher == "aes256-gcm@openssh.com"
        let ivLength = isGCM ? 12 : 16
        let tagLength = isGCM ? 16 : 0
        guard ciphertext.count % 16 == 0, trailing.count == tagLength else {
            throw OpenSSHKeyError.malformed("encrypted section has invalid length")
        }

        var password = Array(passphrase.utf8)
        defer { secureZero(&password) }
        // OpenSSH refuses empty passphrases for encrypted keys; bcrypt_pbkdf rejects them too.
        guard var derived = BcryptPBKDF.deriveKey(password: password, salt: salt, rounds: Int(rounds), keyLength: 32 + ivLength) else {
            throw OpenSSHKeyError.wrongPassphrase
        }
        defer { secureZero(&derived) }
        let key = SymmetricKey(data: derived[0..<32])
        let iv = Array(derived[32...])

        if isGCM {
            guard let nonce = try? AES.GCM.Nonce(data: iv),
                  let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: trailing),
                  let opened = try? AES.GCM.open(box, using: key)
            else { throw OpenSSHKeyError.wrongPassphrase }
            return Array(opened)
        } else {
            let nonce = try AES._CTR.Nonce(nonceBytes: iv)
            return try Array(AES._CTR.decrypt(ciphertext, using: key, nonce: nonce))
        }
    }

    private static func readPrivateKey(_ section: inout SSHReader, expectedPublicKey: SSHPublicKey) throws -> SSHPrivateKey {
        let type = try section.readUTF8String()
        guard type == expectedPublicKey.algorithm.sshName else {
            throw SSHPublicKeyAlgorithm(rawValue: type) == nil ? SSHPublicKey.unsupported(type) : OpenSSHKeyError.publicKeyMismatch
        }
        var key: SSHPrivateKey
        switch expectedPublicKey.algorithm {
        case .ed25519:
            let publicBytes = try section.readString()
            var combined = try section.readString()
            defer { secureZero(&combined) }
            guard publicBytes.count == 32, combined.count == 64 else {
                throw OpenSSHKeyError.malformed("invalid Ed25519 key lengths")
            }
            guard let privateKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: combined[0..<32]) else {
                throw OpenSSHKeyError.malformed("invalid Ed25519 private key")
            }
            guard Array(privateKey.publicKey.rawRepresentation) == publicBytes, Array(combined[32...]) == publicBytes else {
                throw OpenSSHKeyError.publicKeyMismatch
            }
            key = SSHPrivateKey(ed25519: privateKey, comment: "")
        case .ecdsaP256:
            let curve = try section.readUTF8String()
            let point = try section.readString()
            var scalar = try section.readUnsignedMPInt(width: 32)
            defer { secureZero(&scalar) }
            guard curve == SSHPublicKey.p256CurveName else { throw OpenSSHKeyError.malformed("curve mismatch") }
            guard let privateKey = try? P256.Signing.PrivateKey(rawRepresentation: scalar) else {
                throw OpenSSHKeyError.malformed("invalid P-256 private key")
            }
            guard Array(privateKey.publicKey.x963Representation) == point else { throw OpenSSHKeyError.publicKeyMismatch }
            key = SSHPrivateKey(p256: privateKey, comment: "")
        }
        guard key.publicKey == expectedPublicKey else { throw OpenSSHKeyError.publicKeyMismatch }
        key.comment = try section.readUTF8String()
        return key
    }

    // MARK: Serialisation

    /// bcrypt rounds of an export. ssh-keygen's default is 16; more make guessing the
    /// passphrase of a file that got out slower, at a fraction of a second on the phone.
    public static let exportBcryptRounds: UInt32 = 64

    /// Serialises `key` as an **unencrypted** OpenSSH private key file (what
    /// `ssh-keygen -N ""` writes). The result is secret; treat it like the key itself. The
    /// app exports only encrypted files (`serialize(_:comment:passphrase:rounds:)`).
    public static func serialize(_ key: SSHPrivateKey, comment: String? = nil) -> SecretBytes {
        // Cannot throw without encryption.
        try! serialize(key, comment: comment, encryption: nil, check: UInt32.random(in: .min ... .max))
    }

    /// Serialises `key` as an OpenSSH private key file encrypted with `passphrase`: what
    /// `ssh-keygen -N <passphrase> -Z aes256-ctr -a <rounds>` writes (aes256-ctr, bcrypt
    /// with a random 16-byte salt). `ssh-keygen -y -f <file>` and Moshammer's import open it.
    ///
    /// - Throws: `OpenSSHKeyError.emptyPassphrase`, `.kdfRoundsTooHigh`.
    public static func serialize(
        _ key: SSHPrivateKey, comment: String? = nil, passphrase: String, rounds: UInt32 = exportBcryptRounds
    ) throws -> SecretBytes {
        var salt = [UInt8](repeating: 0, count: 16)
        var generator = SystemRandomNumberGenerator()
        for index in salt.indices { salt[index] = generator.next() }
        return try serialize(
            key, comment: comment, encryption: Encryption(passphrase: passphrase, salt: salt, rounds: rounds),
            check: generator.next())
    }

    struct Encryption {
        var passphrase: String
        var salt: [UInt8]
        var rounds: UInt32
    }

    /// The file, with the random parts given (tests reproduce ssh-keygen's output with them).
    static func serialize(_ key: SSHPrivateKey, comment: String?, encryption: Encryption?, check: UInt32) throws -> SecretBytes {
        if let encryption {
            guard !encryption.passphrase.isEmpty else { throw OpenSSHKeyError.emptyPassphrase }
            guard encryption.rounds <= maximumBcryptRounds else { throw OpenSSHKeyError.kdfRoundsTooHigh(encryption.rounds) }
            precondition(encryption.rounds >= 1 && !encryption.salt.isEmpty)
        }
        var section = SSHWriter()
        section.writeUInt32(check)
        section.writeUInt32(check)
        section.writeString(key.algorithm.sshName)
        var raw = key.rawPrivateKey.copyBytes()
        defer { secureZero(&raw) }
        switch key.algorithm {
        case .ed25519:
            let publicBytes = key.publicKey.keyBytes
            section.writeString(publicBytes)
            var combined = raw + publicBytes
            section.writeString(combined)
            secureZero(&combined)
        case .ecdsaP256:
            section.writeString(SSHPublicKey.p256CurveName)
            section.writeString(key.publicKey.keyBytes)
            section.writeMPInt(unsigned: raw)
        }
        section.writeString(comment ?? key.comment)
        // Padded to the cipher's block size: 8 without a cipher, AES's 16 with one.
        let blockSize = encryption == nil ? 8 : 16
        var pad: UInt8 = 1
        while section.bytes.count % blockSize != 0 {
            section.writeRaw([pad])
            pad += 1
        }

        var file = SSHWriter()
        file.writeRaw(authMagic)
        if let encryption {
            file.writeString("aes256-ctr")
            file.writeString("bcrypt")
            var options = SSHWriter()
            options.writeString(encryption.salt)
            options.writeUInt32(encryption.rounds)
            file.writeString(options.bytes)
        } else {
            file.writeString("none")
            file.writeString("none")
            file.writeString([UInt8]())
        }
        file.writeUInt32(1)
        file.writeString(key.publicKey.blob)
        if let encryption {
            var encrypted = try encrypt(section.bytes, encryption)
            section.wipe()
            file.writeString(encrypted)
            secureZero(&encrypted)
        } else {
            file.writeString(section.bytes)
            section.wipe()
        }

        var base64 = Array(file.data.base64EncodedString().utf8)
        file.wipe()
        var text: [UInt8] = Array(beginMarker.utf8) + [0x0A]
        var index = 0
        while index < base64.count {
            let end = min(index + 70, base64.count)
            text += base64[index..<end]
            text.append(0x0A)
            index = end
        }
        secureZero(&base64)
        text += Array(endMarker.utf8) + [0x0A]
        return SecretBytes(consuming: &text)
    }

    private static func encrypt(_ plaintext: [UInt8], _ encryption: Encryption) throws -> [UInt8] {
        var password = Array(encryption.passphrase.utf8)
        defer { secureZero(&password) }
        guard var derived = BcryptPBKDF.deriveKey(
            password: password, salt: encryption.salt, rounds: Int(encryption.rounds), keyLength: 32 + 16)
        else { throw OpenSSHKeyError.emptyPassphrase }
        defer { secureZero(&derived) }
        let key = SymmetricKey(data: derived[0..<32])
        let nonce = try AES._CTR.Nonce(nonceBytes: Array(derived[32...]))
        return try Array(AES._CTR.encrypt(plaintext, using: key, nonce: nonce))
    }

    /// Convenience: `serialize` as a `String` (a copy we cannot wipe).
    public static func serializedString(_ key: SSHPrivateKey, comment: String? = nil) -> String {
        serialize(key, comment: comment).withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
    }
}
