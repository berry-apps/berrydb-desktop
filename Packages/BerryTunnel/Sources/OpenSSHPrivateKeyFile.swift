import Crypto
import Foundation

/// Decodes OpenSSH private key files (`openssh-key-v1`), the format
/// `ssh-keygen` writes by default: Ed25519, RSA and ECDSA keys, unencrypted
/// or encrypted with any cipher OpenSSH offers for key files and the bcrypt
/// KDF.
///
/// Format: PROTOCOL.key in OpenSSH
/// (https://github.com/openssh/openssh-portable/blob/master/PROTOCOL.key).
/// The checks follow `private2_uudecode`, `private2_decrypt`,
/// `sshkey_parse_private2` and the per-type deserializers in OpenSSH 10.6,
/// so every file OpenSSH accepts is accepted here. The one difference in the
/// other direction is text before the BEGIN line, which is skipped here and
/// refused by OpenSSH (`beginLineOffset`). Two checks go further and derive
/// the public key from the private one (Ed25519 seed, ECDSA scalar) instead
/// of only comparing the stored copies, so a damaged file fails here rather
/// than at the server.
///
/// The reader is this app's own rather than an SSH library's because
/// SwiftNIO SSH reads no private key files, and the loader of the SSH
/// library used before it refused keys written with 32 or more bcrypt
/// rounds, the number `ssh-keygen` 10.6 writes by default
/// (https://github.com/orlandos-nl/Citadel/issues/125).
enum OpenSSHPrivateKeyFile {
    static let beginMarker = "-----BEGIN OPENSSH PRIVATE KEY-----"
    static let endMarker = "-----END OPENSSH PRIVATE KEY-----"
    private static let magic = Array("openssh-key-v1\0".utf8)

    enum KDF: Sendable, Equatable {
        case none
        case bcrypt(salt: [UInt8], rounds: UInt32)
    }

    /// The unencrypted header: everything that can be checked before the
    /// passphrase is used.
    struct Envelope: Sendable {
        let cipher: OpenSSHKeyCipher
        let kdf: KDF
        let publicKey: PublicKey
        /// The private section as stored: ciphertext, or plaintext when the
        /// cipher is "none".
        let privateSection: SecretBytes
        let tag: [UInt8]

        /// The work the bcrypt KDF does for this file, in rounds times
        /// 32-byte output blocks: bcrypt_pbkdf runs every round once for each
        /// block of the cipher's key and IV. Zero for an unencrypted file.
        var keyDerivationBlockRounds: Int {
            guard case .bcrypt(_, let rounds) = kdf else { return 0 }
            return Int(rounds) * ((cipher.keyLength + cipher.ivLength + 31) / 32)
        }
    }

    /// A public key from the header, compared with the decrypted key.
    enum PublicKey: Sendable, Equatable {
        case ed25519([UInt8])
        case rsa(publicExponent: [UInt8], modulus: [UInt8])
        case ecdsa(SSHPrivateKey.Curve, point: [UInt8])

        /// In SSH wire format, as in `authorized_keys` and `.pub` files
        /// (RFC 4253 section 6.6, RFC 5656 section 3.1, RFC 8709 section 4).
        var blob: [UInt8] {
            func named(_ type: String) -> [UInt8] { SSHWire.string(Array(type.utf8)) }
            switch self {
            case .ed25519(let key):
                return named("ssh-ed25519") + SSHWire.string(key)
            case .rsa(let exponent, let modulus):
                return named("ssh-rsa") + SSHWire.mpint(exponent) + SSHWire.mpint(modulus)
            case .ecdsa(let curve, let point):
                return named(curve.keyType) + named(curve.identifier) + SSHWire.string(point)
            }
        }
    }

    static func isOpenSSHKey(_ contents: Data) -> Bool {
        contents.withUnsafeBytes { beginLineOffset(in: $0) } != nil
    }

    /// Where the BEGIN marker is on the first line that starts with it,
    /// after any spaces or tabs; a line ends at a line feed or a carriage
    /// return. Lines before it are skipped, as the PEM reader skips them;
    /// OpenSSH's `private2_uudecode` instead requires the file to begin with
    /// the marker. A file with text pasted above the key would otherwise
    /// reach the PEM reader, which would call an OpenSSH key unsupported.
    private static func beginLineOffset(in bytes: UnsafeRawBufferPointer) -> Int? {
        let marker = Array(beginMarker.utf8)
        var index = 0
        while index < bytes.count {
            while index < bytes.count, bytes[index] == 0x20 || bytes[index] == 0x09 {
                index += 1
            }
            if bytes[index...].starts(with: marker) { return index }
            guard let lineEnd = bytes[index...].firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) else { return nil }
            index = lineEnd + 1
        }
        return nil
    }

    // MARK: Decoding

    static func decode(_ contents: Data, passphrase: String?) throws -> SSHPrivateKey {
        try decode(try parseEnvelope(contents), passphrase: passphrase)
    }

    /// Derives the key from the passphrase, when the file is encrypted, and
    /// decodes the private section. Only the derivation takes long.
    static func decode(_ envelope: Envelope, passphrase: String?) throws -> SSHPrivateKey {
        let plaintext: SecretBytes
        switch envelope.kdf {
        case .none:
            plaintext = envelope.privateSection
        case .bcrypt(let salt, let rounds):
            var passphraseBytes = Array((passphrase ?? "").utf8)
            defer { wipe(&passphraseBytes) }
            let cipher = envelope.cipher
            let keyAndIV = try BcryptPBKDF.deriveKey(
                passphrase: passphraseBytes, salt: salt, length: cipher.keyLength + cipher.ivLength, rounds: rounds)
            plaintext = try keyAndIV.withUnsafeBytes { keyAndIV in
                try envelope.privateSection.withUnsafeBytes { section in
                    try envelope.tag.withUnsafeBytes { tag in
                        try cipher.decrypt(section, tag: tag, keyAndIV: keyAndIV)
                    }
                }
            }
        }
        let encrypted = envelope.kdf != .none
        let key = try plaintext.withUnsafeBytes { try parsePrivateSection($0, encrypted: encrypted) }
        guard publicKey(of: key) == envelope.publicKey else { throw SSHKeyError.malformed }
        return key
    }

    /// Reads and checks the header without deriving any key, so a file that
    /// can never be opened is reported before the passphrase is asked for
    /// or the KDF spends time on it.
    static func parseEnvelope(_ contents: Data) throws -> Envelope {
        let binary = try unarmor(contents)
        return try binary.withUnsafeBytes { bytes in
            var reader = SSHWireReader(bytes)
            guard try reader.readBytes(magic.count).elementsEqual(magic) else { throw SSHKeyError.malformed }
            let cipherName = try reader.readName()
            let kdfName = try reader.readName()
            var kdfOptions = SSHWireReader(try reader.readString())
            let keyCount = try reader.readUInt32()
            let publicBlob = try reader.readString()
            let sectionLength = Int(try reader.readUInt32())

            guard let cipher = OpenSSHKeyCipher.named(cipherName) else {
                throw SSHKeyError.unsupportedCipher(cipherName)
            }
            let kdf: KDF
            switch kdfName {
            case "none":
                guard kdfOptions.isAtEnd, cipher.mode == .none else { throw SSHKeyError.malformed }
                kdf = .none
            case "bcrypt":
                // A KDF with no cipher derives a zero-length key, which bcrypt_pbkdf refuses.
                guard cipher.mode != .none else { throw SSHKeyError.malformed }
                let salt = try kdfOptions.readString()
                let rounds = try kdfOptions.readUInt32()
                guard kdfOptions.isAtEnd else { throw SSHKeyError.malformed }
                guard rounds <= BcryptPBKDF.maximumRounds else { throw SSHKeyError.kdfRoundsAboveLimit(rounds) }
                guard rounds >= 1, !salt.isEmpty else { throw SSHKeyError.malformed }
                kdf = .bcrypt(salt: Array(salt), rounds: rounds)
            default:
                throw SSHKeyError.unsupportedKDF(kdfName)
            }
            // OpenSSH has only ever written one key per file and refuses any other count.
            guard keyCount == 1 else { throw SSHKeyError.malformed }
            var publicReader = SSHWireReader(publicBlob)
            let publicKey = try readPublicKey(&publicReader)
            guard publicReader.isAtEnd else { throw SSHKeyError.malformed }

            guard sectionLength >= cipher.blockSize, sectionLength % cipher.blockSize == 0,
                  reader.remaining == sectionLength + cipher.tagLength
            else { throw SSHKeyError.malformed }
            let section = try reader.readBytes(sectionLength)
            let tag = try reader.readBytes(cipher.tagLength)
            return Envelope(
                cipher: cipher, kdf: kdf, publicKey: publicKey,
                privateSection: SecretBytes(copying: section), tag: Array(tag))
        }
    }

    // MARK: Armor

    /// The base64 body between the BEGIN and END lines, decoded. As in
    /// `private2_uudecode`, line breaks inside the body are ignored.
    private static func unarmor(_ contents: Data) throws -> SecretBytes {
        guard contents.count <= SSHPrivateKey.maximumFileSize else { throw SSHKeyError.malformed }
        return try contents.withUnsafeBytes { (file: UnsafeRawBufferPointer) in
            guard let begin = beginLineOffset(in: file),
                  let endLine = find(Array(endMarker.utf8), in: file, from: begin + beginMarker.utf8.count)
            else { throw SSHKeyError.malformed }
            let body = UnsafeRawBufferPointer(rebasing: file[(begin + beginMarker.utf8.count)..<endLine.lowerBound])
            return try Base64.decode(body)
        }
    }

    private static func find(
        _ needle: [UInt8], in haystack: UnsafeRawBufferPointer, from start: Int = 0
    ) -> Range<Int>? {
        guard haystack.count >= needle.count, start <= haystack.count - needle.count else { return nil }
        for offset in start...(haystack.count - needle.count)
        where haystack[offset] == needle[0] && haystack[offset..<offset + needle.count].elementsEqual(needle) {
            return offset..<offset + needle.count
        }
        return nil
    }

    // MARK: Keys

    private static func readPublicKey(_ reader: inout SSHWireReader) throws -> PublicKey {
        let type = try reader.readName()
        switch type {
        case "ssh-ed25519":
            let key = try reader.readString()
            guard key.count == 32 else { throw SSHKeyError.malformed }
            return .ed25519(Array(key))
        case "ssh-rsa":
            let exponent = Array(try reader.readMPInt())
            let modulus = Array(try reader.readMPInt())
            return .rsa(publicExponent: exponent, modulus: modulus)
        default:
            guard let curve = curve(forKeyType: type) else { throw SSHKeyError.unsupportedKeyType(type) }
            guard try reader.readName() == curve.identifier else { throw SSHKeyError.malformed }
            return .ecdsa(curve, point: Array(try reader.readString()))
        }
    }

    private static func curve(forKeyType type: String) -> SSHPrivateKey.Curve? {
        SSHPrivateKey.Curve.allCases.first { $0.keyType == type }
    }

    static func publicKey(of key: SSHPrivateKey) -> PublicKey {
        switch key.material {
        case .ed25519(_, let publicKey): return .ed25519(publicKey)
        case .rsa(let rsa): return .rsa(publicExponent: rsa.publicExponent, modulus: rsa.modulus)
        case .ecdsa(let curve, _, let point): return .ecdsa(curve, point: point)
        }
    }

    /// The decrypted private section (PROTOCOL.key section 3): two equal
    /// check integers, the key in the agent encoding of its type, a
    /// comment, and padding 1, 2, 3, ...
    private static func parsePrivateSection(_ bytes: UnsafeRawBufferPointer, encrypted: Bool) throws -> SSHPrivateKey {
        var reader = SSHWireReader(bytes)
        let check1 = try reader.readUInt32()
        let check2 = try reader.readUInt32()
        // A random value written twice: after decryption with a wrong key
        // the two words match with probability 2^-32 (sshkey.c reports
        // SSH_ERR_KEY_WRONG_PASSPHRASE here). Without encryption a mismatch
        // can only be damage.
        guard check1 == check2 else { throw encrypted ? SSHKeyError.wrongPassphrase : SSHKeyError.malformed }

        let type = try reader.readName()
        switch type {
        case "ssh-ed25519":
            // string public key (32 bytes), string seed || public key (64 bytes).
            let publicKey = try reader.readString()
            let secret = try reader.readString()
            guard publicKey.count == 32, secret.count == 64,
                  UnsafeRawBufferPointer(rebasing: secret[32...]).elementsEqual(publicKey)
            else { throw SSHKeyError.malformed }
            let comment = try readComment(&reader)
            let parsed = try SSHPrivateKey.ed25519(seed: UnsafeRawBufferPointer(rebasing: secret[0..<32]), comment: comment)
            guard case .ed25519(_, let derived) = parsed.material, derived.elementsEqual(publicKey) else {
                throw SSHKeyError.malformed
            }
            try checkPadding(&reader)
            return parsed
        case "ssh-rsa":
            // mpint n, e, d, iqmp, p, q (ssh_rsa_deserialize_private).
            let modulus = try reader.readMPInt()
            let exponent = try reader.readMPInt()
            let privateExponent = try reader.readMPInt()
            let coefficient = try reader.readMPInt()
            let prime1 = try reader.readMPInt()
            let prime2 = try reader.readMPInt()
            let comment = try readComment(&reader)
            let parsed = try SSHPrivateKey.rsa(
                modulus: modulus, publicExponent: exponent, privateExponent: privateExponent,
                prime1: prime1, prime2: prime2, coefficient: coefficient, comment: comment)
            try checkPadding(&reader)
            return parsed
        default:
            guard let curve = curve(forKeyType: type) else { throw SSHKeyError.unsupportedKeyType(type) }
            // string curve, string point Q, mpint scalar (ssh_ecdsa_deserialize_private).
            guard try reader.readName() == curve.identifier else { throw SSHKeyError.malformed }
            let point = try reader.readString()
            let scalar = try reader.readMPInt()
            let comment = try readComment(&reader)
            let parsed = try SSHPrivateKey.ecdsa(curve: curve, scalar: scalar, comment: comment)
            guard case .ecdsa(_, _, let derived) = parsed.material, derived.elementsEqual(point) else {
                throw SSHKeyError.malformed
            }
            try checkPadding(&reader)
            return parsed
        }
    }

    /// Read as `sshbuf_get_cstring` does: any bytes but NUL. Comments are
    /// free text, so bytes that are not UTF-8 are replaced, not refused.
    private static func readComment(_ reader: inout SSHWireReader) throws -> String {
        let raw = try reader.readString()
        guard !raw.contains(0) else { throw SSHKeyError.malformed }
        return String(decoding: raw, as: UTF8.self)
    }

    /// `private2_check_padding`: every remaining byte is the next of 1, 2, 3, ...
    private static func checkPadding(_ reader: inout SSHWireReader) throws {
        let padding = try reader.readBytes(reader.remaining)
        for (index, byte) in padding.enumerated() where byte != UInt8(truncatingIfNeeded: index + 1) {
            throw SSHKeyError.malformed
        }
    }
}

/// Strict base64 (RFC 4648 section 4) for armored key bodies: line breaks
/// and other whitespace are skipped, as `b64_pton` in OpenSSH does; any
/// other character outside the alphabet, or misplaced padding, is refused.
/// Decodes straight into `SecretBytes`, since the body of an unencrypted
/// key is the key itself.
enum Base64 {
    static func decode(_ text: UnsafeRawBufferPointer) throws -> SecretBytes {
        var symbols = 0
        var padding = 0
        for byte in text where !isWhitespace(byte) {
            if byte == UInt8(ascii: "=") {
                padding += 1
            } else {
                // Data after padding, or a character outside the alphabet.
                guard padding == 0, value(of: byte) != nil else { throw SSHKeyError.malformed }
                symbols += 1
            }
        }
        guard (symbols + padding) % 4 == 0, padding <= 2, symbols + padding > 0 else { throw SSHKeyError.malformed }
        let length = (symbols + padding) / 4 * 3 - padding
        return try SecretBytes(count: length) { output in
            var accumulator: UInt32 = 0
            var bits = 0
            var written = 0
            for byte in text where !isWhitespace(byte) && byte != UInt8(ascii: "=") {
                accumulator = accumulator << 6 | UInt32(value(of: byte)!)
                bits += 6
                if bits >= 8 {
                    bits -= 8
                    output[written] = UInt8(truncatingIfNeeded: accumulator >> UInt32(bits))
                    written += 1
                }
            }
            // The unused low bits of the last symbol must be zero (canonical encoding).
            guard written == length, accumulator & ((1 << UInt32(bits)) - 1) == 0 else {
                throw SSHKeyError.malformed
            }
            accumulator = 0
        }
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private static func value(of byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"): return byte - UInt8(ascii: "A")
        case UInt8(ascii: "a")...UInt8(ascii: "z"): return byte - UInt8(ascii: "a") + 26
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return byte - UInt8(ascii: "0") + 52
        case UInt8(ascii: "+"): return 62
        case UInt8(ascii: "/"): return 63
        default: return nil
        }
    }
}
