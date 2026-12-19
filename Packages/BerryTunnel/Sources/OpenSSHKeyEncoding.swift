import Foundation

/// Writes a private key as an unencrypted `openssh-key-v1` file, in memory
/// only.
///
/// The system SSH engine passes the file to `ssh-add -` through a pipe, the
/// only way to give ssh-agent a key without writing it to disk; the key's
/// passphrase never leaves this process, since the file is unencrypted.
///
/// Layout: PROTOCOL.key in the OpenSSH source tree
/// (https://github.com/openssh/openssh-portable/blob/master/PROTOCOL.key);
/// the integer encoding is the SSH `mpint` of RFC 4251 section 5.
enum OpenSSHKeyEncoding {
    /// The file as Citadel's parser takes it. The returned `String` cannot
    /// be wiped, nor can whatever Citadel's parser allocates while reading
    /// it; the caller drops the string as soon as the parse returns. Remove
    /// this function when BerryTunnel stops using Citadel, or when Citadel
    /// gains a byte-based initializer.
    static func rsaPrivateKeyFile(_ key: SSHPrivateKey.RSAComponents) -> String {
        privateKeyPEM(SSHPrivateKey(material: .rsa(key), comment: "")).withUnsafeBytes {
            String(decoding: $0, as: UTF8.self)
        }
    }

    /// The file with its `-----BEGIN OPENSSH PRIVATE KEY-----` armour and
    /// base64 lines of 70 characters, as `ssh-keygen` writes them. Every
    /// byte, the binary form and its base64, is written once into a buffer
    /// sized in advance and wiped on release; the private components are
    /// copied into it straight from their own wiped buffers, with no
    /// intermediate arrays.
    static func privateKeyPEM(_ key: SSHPrivateKey) -> SecretBytes {
        let binary = privateKeyBinary(key)
        let begin = Array((OpenSSHPrivateKeyFile.beginMarker + "\n").utf8)
        let end = Array((OpenSSHPrivateKeyFile.endMarker + "\n").utf8)
        let encodedLength = (binary.count + 2) / 3 * 4
        let lineBreaks = (encodedLength + lineLength - 1) / lineLength
        return SecretBytes(count: begin.count + encodedLength + lineBreaks + end.count) { buffer in
            var offset = 0
            func put(_ byte: UInt8) {
                buffer[offset] = byte
                offset += 1
            }
            begin.forEach(put)
            binary.withUnsafeBytes { bytes in
                var column = 0
                var index = 0
                while index < bytes.count {
                    let count = min(3, bytes.count - index)
                    let b0 = bytes[index]
                    let b1 = count > 1 ? bytes[index + 1] : 0
                    let b2 = count > 2 ? bytes[index + 2] : 0
                    for position in 0..<4 {
                        // Computed one at a time rather than kept in an
                        // array, which would be a heap copy nothing wipes.
                        let sextet: UInt8
                        switch position {
                        case 0: sextet = b0 >> 2
                        case 1: sextet = (b0 & 0x03) << 4 | b1 >> 4
                        case 2: sextet = (b1 & 0x0F) << 2 | b2 >> 6
                        default: sextet = b2 & 0x3F
                        }
                        put(position <= count ? base64Alphabet[Int(sextet)] : UInt8(ascii: "="))
                        column += 1
                        if column == lineLength {
                            put(UInt8(ascii: "\n"))
                            column = 0
                        }
                    }
                    index += 3
                }
                if column != 0 { put(UInt8(ascii: "\n")) }
            }
            end.forEach(put)
            precondition(offset == buffer.count)
        }
    }

    private static let lineLength = 70
    private static let base64Alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)

    private static func privateKeyBinary(_ key: SSHPrivateKey) -> SecretBytes {
        let keyType = Array(key.keyType.utf8)
        let none = Array("none".utf8)
        let publicBlob = key.publicKeyBlob

        // The private section of each key type, in the order
        // `sshkey_private_serialize` of OpenSSH writes it after the key
        // type: ed25519 the public key and the 64-byte seed and public key,
        // ECDSA the curve, the point and the scalar, RSA n, e, d, iqmp, p
        // and q.
        let fieldsLength: Int
        switch key.material {
        case .ed25519(_, let publicKey):
            fieldsLength = 4 + publicKey.count + 4 + 32 + publicKey.count
        case .ecdsa(let curve, let scalar, let point):
            fieldsLength = 4 + curve.identifier.utf8.count + 4 + point.count
                + scalar.withUnsafeBytes(SSHWireWriter.mpintLength)
        case .rsa(let rsa):
            fieldsLength = rsa.modulus.withUnsafeBytes(SSHWireWriter.mpintLength)
                + rsa.publicExponent.withUnsafeBytes(SSHWireWriter.mpintLength)
                + rsaSecrets(rsa).reduce(0) { $0 + $1.withUnsafeBytes(SSHWireWriter.mpintLength) }
        }
        let unpaddedSection = 8  // Two check words.
            + 4 + keyType.count
            + fieldsLength
            + 4  // Empty comment.
        // With cipher "none" the block size is 8.
        let sectionLength = (unpaddedSection + 7) / 8 * 8
        let fileLength = magic.count
            + 2 * (4 + none.count)  // Cipher and KDF names.
            + 4  // Empty KDF options.
            + 4  // Number of keys.
            + 4 + publicBlob.count
            + 4 + sectionLength

        return SecretBytes(count: fileLength) { buffer in
            var writer = SSHWireWriter(buffer)
            writer.write(magic)
            writer.writeString(none)  // Cipher.
            writer.writeString(none)  // KDF.
            writer.writeString([])  // KDF options.
            writer.writeUInt32(1)  // Number of keys.
            writer.writeString(publicBlob)
            writer.writeUInt32(sectionLength)
            writer.writeUInt32(0)  // Two equal check words; zero is valid.
            writer.writeUInt32(0)
            writer.writeString(keyType)
            switch key.material {
            case .ed25519(let seed, let publicKey):
                writer.writeString(publicKey)
                writer.writeUInt32(32 + publicKey.count)
                seed.withUnsafeBytes { writer.write($0) }
                writer.write(publicKey)
            case .ecdsa(let curve, let scalar, let point):
                writer.writeString(Array(curve.identifier.utf8))
                writer.writeString(point)
                scalar.withUnsafeBytes { writer.writeMPInt($0) }
            case .rsa(let rsa):
                rsa.modulus.withUnsafeBytes { writer.writeMPInt($0) }
                rsa.publicExponent.withUnsafeBytes { writer.writeMPInt($0) }
                for secret in rsaSecrets(rsa) {
                    secret.withUnsafeBytes { writer.writeMPInt($0) }
                }
            }
            writer.writeString([])  // Comment.
            // Padding is 1, 2, 3, ... up to the end of the section, which
            // is the end of the file.
            var pad: UInt8 = 1
            while !writer.isAtEnd {
                writer.write([pad])
                pad += 1
            }
        }
    }

    /// The secret RSA components in the order of the private section.
    private static func rsaSecrets(_ key: SSHPrivateKey.RSAComponents) -> [SecretBytes] {
        [key.privateExponent, key.coefficient, key.prime1, key.prime2]
    }

    private static let magic = Array("openssh-key-v1\0".utf8)
}

/// Writes SSH binary encodings (RFC 4251 section 5) into a buffer sized in
/// advance. Writing past its end is a programming error and traps.
private struct SSHWireWriter {
    private let buffer: UnsafeMutableRawBufferPointer
    private var offset = 0

    init(_ buffer: UnsafeMutableRawBufferPointer) {
        self.buffer = buffer
    }

    var isAtEnd: Bool { offset == buffer.count }

    /// The encoded length of an `mpint` holding a non-negative magnitude:
    /// the length field, the bytes without leading zeros, and one zero byte
    /// when the top bit is set.
    static func mpintLength(_ magnitude: UnsafeRawBufferPointer) -> Int {
        let significant = magnitude.drop { $0 == 0 }
        return 4 + significant.count + (significant.first.map { $0 & 0x80 != 0 ? 1 : 0 } ?? 0)
    }

    mutating func write(_ bytes: UnsafeRawBufferPointer) {
        precondition(bytes.count <= buffer.count - offset)
        if !bytes.isEmpty {
            UnsafeMutableRawBufferPointer(rebasing: buffer[offset..<offset + bytes.count]).copyMemory(from: bytes)
        }
        offset += bytes.count
    }

    mutating func write(_ bytes: [UInt8]) {
        bytes.withUnsafeBytes { write($0) }
    }

    mutating func writeUInt32(_ value: Int) {
        precondition(value >= 0 && value <= Int(UInt32.max))
        write(SSHWire.uint32(value))
    }

    mutating func writeString(_ bytes: [UInt8]) {
        writeUInt32(bytes.count)
        write(bytes)
    }

    mutating func writeMPInt(_ magnitude: UnsafeRawBufferPointer) {
        let significant = UnsafeRawBufferPointer(rebasing: magnitude.drop { $0 == 0 })
        let needsZero = significant.first.map { $0 & 0x80 != 0 } ?? false
        writeUInt32(significant.count + (needsZero ? 1 : 0))
        if needsZero { write([0]) }
        write(significant)
    }
}
