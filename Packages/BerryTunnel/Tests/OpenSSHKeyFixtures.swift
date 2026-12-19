import Foundation
import Testing

/// Private keys written by `ssh-keygen` (OpenSSH 10.6p1) and committed under
/// `Fixtures/OpenSSHKeys`; `generate.sh` there regenerates them. Every key is
/// a throwaway made for these tests.
enum OpenSSHKeyFixtures {
    static let passphrase = "berrydb-test-only-passphrase"

    static let types = ["ed25519", "rsa", "ecdsa-p256", "ecdsa-p384", "ecdsa-p521"]

    /// Every cipher `ssh-keygen -Z` accepts, as listed in the `ciphers` table
    /// of OpenSSH's cipher.c and by `ssh -Q cipher`.
    static let ciphers = [
        "3des-cbc",
        "aes128-cbc", "aes192-cbc", "aes256-cbc",
        "aes128-ctr", "aes192-ctr", "aes256-ctr",
        "aes128-gcm@openssh.com", "aes256-gcm@openssh.com",
        "chacha20-poly1305@openssh.com",
    ]

    static let rounds = [16, 24, 32]

    struct Variant: Sendable, CustomTestStringConvertible {
        let type: String
        let cipher: String
        let rounds: Int

        var name: String { "\(cipher)-a\(rounds)" }
        var testDescription: String { "\(type)/\(name)" }
    }

    static let encryptedVariants: [Variant] = types.flatMap { type in
        ciphers.flatMap { cipher in rounds.map { Variant(type: type, cipher: cipher, rounds: $0) } }
    }

    static var directory: URL {
        get throws {
            URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("Fixtures").appendingPathComponent("OpenSSHKeys")
        }
    }

    static func file(_ type: String, _ name: String) throws -> Data {
        try Data(contentsOf: try directory.appendingPathComponent(type).appendingPathComponent(name))
    }

    static func unencrypted(_ type: String) throws -> Data {
        try file(type, "unencrypted")
    }

    static func encrypted(_ variant: Variant) throws -> Data {
        try file(variant.type, variant.name)
    }

    /// The public key blob from `<type>/key.pub` (`<key type> <base64> <comment>`).
    static func publicKeyBlob(_ type: String) throws -> [UInt8] {
        let line = String(decoding: try file(type, "key.pub"), as: UTF8.self)
        let fields = line.split(whereSeparator: \.isWhitespace)
        try #require(fields.count >= 2)
        return [UInt8](try #require(Data(base64Encoded: String(fields[1]))))
    }

    static func comment(_ type: String) -> String {
        "berrydb test fixture \(type)"
    }
}

/// The fields of an `openssh-key-v1` file (PROTOCOL.key in OpenSSH), split
/// so a test can change one and write the file back out.
struct OpenSSHKeyFileParts {
    var cipher: String
    var kdf: String
    var kdfOptions: [UInt8]
    var keyCount: UInt32
    var publicKey: [UInt8]
    var encryptedLength: UInt32
    /// The encrypted private section, any authentication tag, and whatever
    /// else follows in the file.
    var payload: [UInt8]

    init(armored: Data) throws {
        let text = String(decoding: armored, as: UTF8.self)
        let body = text.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        var reader = Reader(bytes: [UInt8](try #require(Data(base64Encoded: body))))
        try #require(reader.take(15) == Array("openssh-key-v1\0".utf8))
        cipher = String(decoding: try reader.string(), as: UTF8.self)
        kdf = String(decoding: try reader.string(), as: UTF8.self)
        kdfOptions = try reader.string()
        keyCount = try reader.uint32()
        publicKey = try reader.string()
        encryptedLength = try reader.uint32()
        payload = reader.rest()
    }

    /// The bcrypt KDF options: string salt, uint32 rounds.
    var bcryptRounds: UInt32 {
        get { UInt32(bigEndianBytes: kdfOptions.suffix(4)) }
        set { kdfOptions = kdfOptions.dropLast(4) + newValue.bigEndianBytes }
    }

    func binary() -> [UInt8] {
        var out = Array("openssh-key-v1\0".utf8)
        out += Self.string(Array(cipher.utf8))
        out += Self.string(Array(kdf.utf8))
        out += Self.string(kdfOptions)
        out += keyCount.bigEndianBytes
        out += Self.string(publicKey)
        out += encryptedLength.bigEndianBytes
        out += payload
        return out
    }

    func armored() -> Data {
        Self.armor(binary())
    }

    static func armor(_ binary: [UInt8]) -> Data {
        let base64 = Data(binary).base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return Data("-----BEGIN OPENSSH PRIVATE KEY-----\n\(base64)\n-----END OPENSSH PRIVATE KEY-----\n".utf8)
    }

    static func string(_ bytes: [UInt8]) -> [UInt8] {
        UInt32(bytes.count).bigEndianBytes + bytes
    }

    struct Reader {
        let bytes: [UInt8]
        var offset = 0

        mutating func take(_ count: Int) throws -> [UInt8] {
            try #require(count <= bytes.count - offset)
            defer { offset += count }
            return Array(bytes[offset..<offset + count])
        }

        mutating func uint32() throws -> UInt32 {
            UInt32(bigEndianBytes: try take(4)[...])
        }

        mutating func string() throws -> [UInt8] {
            try take(Int(try uint32()))
        }

        mutating func rest() -> [UInt8] {
            defer { offset = bytes.count }
            return Array(bytes[offset...])
        }
    }
}

extension UInt32 {
    var bigEndianBytes: [UInt8] {
        [UInt8(self >> 24), UInt8(self >> 16 & 0xFF), UInt8(self >> 8 & 0xFF), UInt8(self & 0xFF)]
    }

    init(bigEndianBytes bytes: ArraySlice<UInt8>) {
        self = bytes.reduce(0) { $0 << 8 | UInt32($1) }
    }
}
