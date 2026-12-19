import Crypto
import Foundation

/// A private key reduced to its raw components, independent of any SSH
/// library, so whichever SSH engine connects can build its own key type
/// from it. Produced by `OpenSSHPrivateKeyFile` and `PEMPrivateKey`; the
/// constructors below check that the components belong together.
///
/// Integers are unsigned big-endian magnitudes without leading zero bytes.
/// Secret components live in `SecretBytes`, which wipes them when the key
/// is released.
struct SSHPrivateKey: Sendable, Equatable {
    enum Curve: Sendable, Equatable, CaseIterable {
        case p256, p384, p521

        /// The curve name used in key types and key blobs (RFC 5656 section 6.1).
        var identifier: String {
            switch self {
            case .p256: return "nistp256"
            case .p384: return "nistp384"
            case .p521: return "nistp521"
            }
        }

        var keyType: String { "ecdsa-sha2-" + identifier }

        /// Bytes in a private scalar and in each coordinate.
        var scalarLength: Int {
            switch self {
            case .p256: return 32
            case .p384: return 48
            case .p521: return 66
            }
        }

        /// An uncompressed point: 0x04, then x and y (SEC 1 section 2.3.3).
        var pointLength: Int { 1 + 2 * scalarLength }
    }

    struct RSAComponents: Sendable, Equatable {
        let modulus: [UInt8]
        let publicExponent: [UInt8]
        let privateExponent: SecretBytes
        let prime1: SecretBytes
        let prime2: SecretBytes
        /// prime2⁻¹ mod prime1, called iqmp by OpenSSH and coefficient by PKCS #1.
        let coefficient: SecretBytes
    }

    enum Material: Sendable, Equatable {
        case ed25519(seed: SecretBytes, publicKey: [UInt8])
        case rsa(RSAComponents)
        case ecdsa(curve: Curve, privateScalar: SecretBytes, publicPoint: [UInt8])
    }

    let material: Material
    let comment: String

    /// OpenSSH refuses RSA keys below 1024 bits (`SSH_RSA_MINIMUM_MODULUS_SIZE`
    /// in sshkey.h of OpenSSH 10.6), so a server would too.
    static let minimumRSAModulusBits = 1024

    var keyType: String {
        switch material {
        case .ed25519: return "ssh-ed25519"
        case .rsa: return "ssh-rsa"
        case .ecdsa(let curve, _, _): return curve.keyType
        }
    }

    /// The public key in SSH wire format, as in `authorized_keys` and
    /// `.pub` files (RFC 4253 section 6.6, RFC 5656 section 3.1, RFC 8709 section 4).
    var publicKeyBlob: [UInt8] {
        var blob = SSHWire.string(Array(keyType.utf8))
        switch material {
        case .ed25519(_, let publicKey):
            blob += SSHWire.string(publicKey)
        case .rsa(let rsa):
            blob += SSHWire.mpint(rsa.publicExponent) + SSHWire.mpint(rsa.modulus)
        case .ecdsa(let curve, _, let point):
            blob += SSHWire.string(Array(curve.identifier.utf8)) + SSHWire.string(point)
        }
        return blob
    }

    // MARK: Validating constructors

    /// An Ed25519 key from its 32-byte seed (RFC 8032 section 5.1.5).
    static func ed25519(seed: UnsafeRawBufferPointer, comment: String) throws -> SSHPrivateKey {
        guard seed.count == 32 else { throw SSHKeyError.malformed }
        let key: Curve25519.Signing.PrivateKey
        do {
            key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        } catch {
            throw SSHKeyError.malformed
        }
        return SSHPrivateKey(
            material: .ed25519(seed: SecretBytes(copying: seed), publicKey: Array(key.publicKey.rawRepresentation)),
            comment: comment)
    }

    /// An ECDSA key from its private scalar, any length up to the curve's,
    /// leading zeros allowed. The public point is derived, so it always
    /// matches; CryptoKit rejects a scalar of zero or not below the group order.
    static func ecdsa(curve: Curve, scalar: UnsafeRawBufferPointer, comment: String) throws -> SSHPrivateKey {
        let significant = scalar.drop { $0 == 0 }
        guard significant.count <= curve.scalarLength else { throw SSHKeyError.malformed }
        let padded = SecretBytes(count: curve.scalarLength) { destination in
            UnsafeMutableRawBufferPointer(rebasing: destination[(curve.scalarLength - significant.count)...])
                .copyMemory(from: UnsafeRawBufferPointer(rebasing: significant))
        }
        let point: Data
        do {
            point = try padded.withUnsafeBytes { raw in
                switch curve {
                case .p256: return try P256.Signing.PrivateKey(rawRepresentation: raw).publicKey.x963Representation
                case .p384: return try P384.Signing.PrivateKey(rawRepresentation: raw).publicKey.x963Representation
                case .p521: return try P521.Signing.PrivateKey(rawRepresentation: raw).publicKey.x963Representation
                }
            }
        } catch {
            throw SSHKeyError.malformed
        }
        return SSHPrivateKey(
            material: .ecdsa(curve: curve, privateScalar: padded, publicPoint: Array(point)), comment: comment)
    }

    /// An RSA key from its components, each a big-endian magnitude.
    static func rsa(
        modulus: UnsafeRawBufferPointer, publicExponent: UnsafeRawBufferPointer,
        privateExponent: UnsafeRawBufferPointer, prime1: UnsafeRawBufferPointer,
        prime2: UnsafeRawBufferPointer, coefficient: UnsafeRawBufferPointer, comment: String
    ) throws -> SSHPrivateKey {
        let modulus = Array(modulus.drop { $0 == 0 })
        let publicExponent = Array(publicExponent.drop { $0 == 0 })
        guard let top = modulus.first else { throw SSHKeyError.malformed }
        let bits = (modulus.count - 1) * 8 + (8 - top.leadingZeroBitCount)
        guard bits >= minimumRSAModulusBits else {
            throw SSHKeyError.unsupported(
                "RSA keys shorter than \(minimumRSAModulusBits) bits are refused by OpenSSH. Use a longer key.")
        }
        func secret(_ value: UnsafeRawBufferPointer) throws -> SecretBytes {
            let significant = UnsafeRawBufferPointer(rebasing: value.drop { $0 == 0 })
            // Zero for any of these makes the CRT parameters OpenSSH derives undefined.
            guard !significant.isEmpty else { throw SSHKeyError.malformed }
            return SecretBytes(copying: significant)
        }
        guard !publicExponent.isEmpty else { throw SSHKeyError.malformed }
        return SSHPrivateKey(
            material: .rsa(RSAComponents(
                modulus: modulus, publicExponent: publicExponent,
                privateExponent: try secret(privateExponent), prime1: try secret(prime1),
                prime2: try secret(prime2), coefficient: try secret(coefficient))),
            comment: comment)
    }
}

/// SSH binary encodings (RFC 4251 section 5).
enum SSHWire {
    static func uint32(_ value: Int) -> [UInt8] {
        [UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
         UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
    }

    static func string(_ bytes: [UInt8]) -> [UInt8] {
        uint32(bytes.count) + bytes
    }

    /// A non-negative integer from its big-endian magnitude: no redundant
    /// leading zeros, plus one zero byte when the top bit is set so the
    /// value does not read as negative.
    static func mpint(_ magnitude: [UInt8]) -> [UInt8] {
        let trimmed = Array(magnitude.drop { $0 == 0 })
        if let first = trimmed.first, first & 0x80 != 0 { return string([0] + trimmed) }
        return string(trimmed)
    }
}

extension SSHPrivateKey {
    /// Key files are a few kilobytes (a 16384-bit RSA key, the largest
    /// OpenSSH writes, takes about 12 KiB); anything far larger is not a key.
    static let maximumFileSize = 1 << 20

    /// Decodes a private key file in the OpenSSH format or one of the
    /// classic PEM formats. Runs the bcrypt KDF for encrypted OpenSSH keys,
    /// which can take hours. `SSHTunnel.loadPrivateKey` instead runs
    /// `prepare` and the KDF as separate jobs on `KeyDecodingPool`.
    static func decode(fileContents: Data, passphrase: String?) throws -> SSHPrivateKey {
        switch try prepare(fileContents: fileContents, passphrase: passphrase) {
        case .decoded(let key):
            return key
        case .needsKeyDerivation(let envelope):
            return try decode(envelope, passphrase: passphrase)
        }
    }

    /// A key file read as far as it goes without the bcrypt KDF.
    enum PreparedFile: Sendable {
        case decoded(SSHPrivateKey)
        /// An encrypted OpenSSH key, checked as far as it can be before
        /// `decode(_:passphrase:)` derives the key.
        case needsKeyDerivation(OpenSSHPrivateKeyFile.Envelope)
    }

    /// Decodes everything but an encrypted OpenSSH key's private section,
    /// which needs the bcrypt KDF. A PEM key's KDF runs here: PBKDF2 is
    /// capped at 2,000,000 iterations (`PEMDecryption`), and the classic
    /// PEM derivation is a single MD5 pass.
    static func prepare(fileContents: Data, passphrase: String?) throws -> PreparedFile {
        try mappingErrors {
            // Some editors start a UTF-8 file with a byte order mark, which
            // neither reader expects before the BEGIN line. A slice shares the
            // buffer, so the key bytes are not copied.
            let contents = fileContents.starts(with: [0xEF, 0xBB, 0xBF]) ? fileContents.dropFirst(3) : fileContents
            guard contents.count <= maximumFileSize else { throw SSHKeyError.malformed }
            if OpenSSHPrivateKeyFile.isOpenSSHKey(contents) {
                let envelope = try OpenSSHPrivateKeyFile.parseEnvelope(contents)
                guard envelope.kdf != .none else {
                    return .decoded(try OpenSSHPrivateKeyFile.decode(envelope, passphrase: passphrase))
                }
                guard let passphrase, !passphrase.isEmpty else { throw SSHKeyError.passphraseRequired }
                return .needsKeyDerivation(envelope)
            }
            // PEMArmor finds the first block labelled as a private key, after
            // any blank lines or an "EC PARAMETERS" block before it.
            let text = String(decoding: contents, as: UTF8.self)
            guard text.contains("PRIVATE KEY-----") else { throw SSHKeyError.malformed }
            return .decoded(try PEMPrivateKey.parse(pem: text, passphrase: passphrase))
        }
    }

    /// Runs the bcrypt KDF and decodes the private section.
    static func decode(_ envelope: OpenSSHPrivateKeyFile.Envelope, passphrase: String?) throws -> SSHPrivateKey {
        try mappingErrors { try OpenSSHPrivateKeyFile.decode(envelope, passphrase: passphrase) }
    }

    /// Reports any error that is not an `SSHKeyError` as a damaged file.
    private static func mappingErrors<Result>(_ body: () throws -> Result) throws -> Result {
        do {
            return try body()
        } catch let error as SSHKeyError {
            throw error
        } catch {
            throw SSHKeyError.malformed
        }
    }
}
