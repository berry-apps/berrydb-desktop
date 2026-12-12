import Foundation

/// Reads ASN.1 DER (ITU-T X.690) one element at a time.
///
/// Key files come from the user's disk, so every length is checked against
/// the bytes that remain, and encodings DER forbids are rejected instead of
/// tolerated: indefinite lengths, lengths that are longer than necessary,
/// multi-byte tags, and integers with redundant leading bytes.
struct DERReader {
    struct Malformed: Error, Equatable {}

    enum Tag {
        static let integer: UInt8 = 0x02
        static let bitString: UInt8 = 0x03
        static let octetString: UInt8 = 0x04
        static let null: UInt8 = 0x05
        static let objectIdentifier: UInt8 = 0x06
        static let sequence: UInt8 = 0x30
        /// Context-specific, constructed, number 0 (`[0]`).
        static let context0: UInt8 = 0xA0
        static let context1: UInt8 = 0xA1
        /// `[1] IMPLICIT BIT STRING`, the optional public key of RFC 5958 section 2.
        static let publicKeyImplicit: UInt8 = 0x81
    }

    private let bytes: [UInt8]
    private var offset = 0

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var isAtEnd: Bool { offset == bytes.count }

    /// Tag of the next element without consuming it.
    var nextTag: UInt8? { offset < bytes.count ? bytes[offset] : nil }

    /// Consumes the next element, which must carry `tag`, and returns its content.
    mutating func read(tag: UInt8) throws -> [UInt8] {
        guard offset < bytes.count, bytes[offset] == tag, tag & 0x1F != 0x1F else { throw Malformed() }
        var cursor = offset + 1
        guard cursor < bytes.count else { throw Malformed() }
        let first = bytes[cursor]
        cursor += 1

        var length = Int(first)
        if first >= 0x80 {
            // 0x80 is the indefinite form, which DER does not allow.
            let count = Int(first & 0x7F)
            guard count >= 1, count <= 4, cursor + count <= bytes.count else { throw Malformed() }
            // A leading zero byte means the length could have been written shorter.
            guard bytes[cursor] != 0 else { throw Malformed() }
            length = 0
            for byte in bytes[cursor..<cursor + count] { length = (length << 8) | Int(byte) }
            cursor += count
            // Lengths below 128 must use the short form.
            guard length >= 0x80 else { throw Malformed() }
        }
        guard length <= bytes.count - cursor else { throw Malformed() }
        offset = cursor + length
        return Array(bytes[cursor..<cursor + length])
    }

    mutating func readSequence() throws -> DERReader {
        DERReader(try read(tag: Tag.sequence))
    }

    mutating func readOctetString() throws -> [UInt8] {
        try read(tag: Tag.octetString)
    }

    mutating func readObjectIdentifier() throws -> [UInt8] {
        let oid = try read(tag: Tag.objectIdentifier)
        guard !oid.isEmpty else { throw Malformed() }
        return oid
    }

    /// Reads a non-negative INTEGER and returns its magnitude without the sign byte.
    mutating func readUnsignedInteger() throws -> [UInt8] {
        let content = try read(tag: Tag.integer)
        guard let first = content.first, first & 0x80 == 0 else { throw Malformed() }
        if content.count > 1, first == 0, content[1] & 0x80 == 0 { throw Malformed() }
        return first == 0 && content.count > 1 ? Array(content.dropFirst()) : content
    }

    /// Reads a small non-negative INTEGER such as a version or an iteration count.
    mutating func readSmallInteger() throws -> Int {
        let magnitude = try readUnsignedInteger()
        guard magnitude.count <= 4 else { throw Malformed() }
        return magnitude.reduce(0) { ($0 << 8) | Int($1) }
    }
}

/// Dotted object identifiers as the DER content bytes they encode to, so the
/// comparisons in the key readers need no decoding step.
enum OID {
    // RFC 8017 appendix A.1: rsaEncryption.
    static let rsaEncryption: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]
    // RFC 5480 section 2.1.1: id-ecPublicKey.
    static let ecPublicKey: [UInt8] = [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]
    // RFC 5480 section 2.1.1.1: secp256r1, secp384r1, secp521r1.
    static let secp256r1: [UInt8] = [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]
    static let secp384r1: [UInt8] = [0x2B, 0x81, 0x04, 0x00, 0x22]
    static let secp521r1: [UInt8] = [0x2B, 0x81, 0x04, 0x00, 0x23]
    // RFC 8410 section 3: id-Ed25519.
    static let ed25519: [UInt8] = [0x2B, 0x65, 0x70]
    // RFC 8018 appendix A: id-PBES2, id-PBKDF2, hmacWithSHA1 (RFC 8018 B.1.1), hmacWithSHA256 (B.1.2).
    static let pbes2: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x05, 0x0D]
    static let pbkdf2: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x05, 0x0C]
    static let hmacWithSHA1: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x02, 0x07]
    static let hmacWithSHA256: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x02, 0x09]
    // RFC 8018 appendix B.2: des-EDE3-CBC. NIST CSOR: aes128/192/256-CBC-PAD.
    static let desEDE3CBC: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x03, 0x07]
    static let aes128CBC: [UInt8] = [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x01, 0x02]
    static let aes192CBC: [UInt8] = [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x01, 0x16]
    static let aes256CBC: [UInt8] = [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x01, 0x2A]
    // scrypt, registered by the OpenSSL project (1.3.6.1.4.1.11591.4.11); named here only to report it as unsupported.
    static let scrypt: [UInt8] = [0x2B, 0x06, 0x01, 0x04, 0x01, 0xDA, 0x47, 0x04, 0x0B]
}
