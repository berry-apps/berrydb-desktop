import Foundation

/// Writes an RSA key as an unencrypted `openssh-key-v1` file.
///
/// Citadel can build an RSA private key only from an OpenSSH-format string:
/// its other public initializer takes BoringSSL `BIGNUM` pointers
/// (Sources/Citadel/Algorithms/RSA.swift at the pinned revision), and this
/// target cannot import BoringSSL. A decoded key is therefore re-expressed
/// in that format in memory and handed to Citadel's own parser; nothing is
/// written to disk. No upstream Citadel issue asks for a byte-based
/// initializer; https://github.com/orlandos-nl/Citadel/issues/14 is related,
/// a failed attempt to rebuild an `Insecure.RSA.PrivateKey` from stored
/// bytes. Remove this type when BerryTunnel stops using Citadel, or when
/// Citadel gains such an initializer.
///
/// Layout: PROTOCOL.key in the OpenSSH source tree
/// (https://github.com/openssh/openssh-portable/blob/master/PROTOCOL.key);
/// the integer encoding is the SSH `mpint` of RFC 4251 section 5.
enum OpenSSHKeyEncoding {
    /// The file's bytes are written once, into a buffer sized in advance and
    /// wiped on release; the private components are copied into it straight
    /// from their own wiped buffers, with no intermediate arrays. Two copies
    /// are out of reach: the returned base64 `String`, which cannot be
    /// wiped, and whatever Citadel's parser allocates while reading it. The
    /// caller drops the string as soon as the parse returns.
    static func rsaPrivateKeyFile(_ key: SSHPrivateKey.RSAComponents) -> String {
        let keyType = Array("ssh-rsa".utf8)
        let none = Array("none".utf8)
        let publicBlob = SSHWire.string(keyType) + SSHWire.mpint(key.publicExponent) + SSHWire.mpint(key.modulus)
        // The order of the private section for ssh-rsa (sshkey_private_serialize).
        let secrets = [key.privateExponent, key.coefficient, key.prime1, key.prime2]

        let unpaddedSection = 8  // Two check words.
            + 4 + keyType.count
            + key.modulus.withUnsafeBytes(SSHWireWriter.mpintLength)
            + key.publicExponent.withUnsafeBytes(SSHWireWriter.mpintLength)
            + secrets.reduce(0) { $0 + $1.withUnsafeBytes(SSHWireWriter.mpintLength) }
            + 4  // Empty comment.
        // With cipher "none" the block size is 8.
        let sectionLength = (unpaddedSection + 7) / 8 * 8
        let fileLength = magic.count
            + 2 * (4 + none.count)  // Cipher and KDF names.
            + 4  // Empty KDF options.
            + 4  // Number of keys.
            + 4 + publicBlob.count
            + 4 + sectionLength

        let file = SecretBytes(count: fileLength) { buffer in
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
            key.modulus.withUnsafeBytes { writer.writeMPInt($0) }
            key.publicExponent.withUnsafeBytes { writer.writeMPInt($0) }
            for secret in secrets {
                secret.withUnsafeBytes { writer.writeMPInt($0) }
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

        let base64 = file.withUnsafeBytes { bytes in
            // The Data borrows the buffer instead of copying it.
            Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes.baseAddress!), count: bytes.count,
                 deallocator: .none)
                .base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        }
        return OpenSSHPrivateKeyFile.beginMarker + "\n" + base64 + "\n" + OpenSSHPrivateKeyFile.endMarker + "\n"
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
