import Foundation

/// Writes an RSA key as an unencrypted `openssh-key-v1` file.
///
/// Citadel can build an RSA private key only from an OpenSSH-format string
/// (its public initializer takes BoringSSL big-number pointers that this
/// target cannot reach), so a key read from PKCS#1 is re-expressed in that
/// format in memory and handed to Citadel's own parser. Nothing is written
/// to disk.
///
/// Layout: PROTOCOL.key in the OpenSSH source tree
/// (https://github.com/openssh/openssh-portable/blob/master/PROTOCOL.key);
/// the integer encoding is the SSH `mpint` of RFC 4251 section 5.
enum OpenSSHKeyEncoding {
    struct RSAComponents {
        var modulus: [UInt8]
        var publicExponent: [UInt8]
        var privateExponent: [UInt8]
        var prime1: [UInt8]
        var prime2: [UInt8]
        var coefficient: [UInt8]
    }

    static func rsaPrivateKeyFile(_ key: RSAComponents) -> String {
        var publicBlob = Data()
        appendString(&publicBlob, Data("ssh-rsa".utf8))
        appendMPInt(&publicBlob, key.publicExponent)
        appendMPInt(&publicBlob, key.modulus)

        var secret = Data()
        secret.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0])  // Two equal check words; zero is valid.
        appendString(&secret, Data("ssh-rsa".utf8))
        appendMPInt(&secret, key.modulus)
        appendMPInt(&secret, key.publicExponent)
        appendMPInt(&secret, key.privateExponent)
        appendMPInt(&secret, key.coefficient)
        appendMPInt(&secret, key.prime1)
        appendMPInt(&secret, key.prime2)
        appendString(&secret, Data())  // Comment.
        // With cipher "none" the block size is 8; padding is 1, 2, 3, ...
        var pad: UInt8 = 1
        while secret.count % 8 != 0 {
            secret.append(pad)
            pad += 1
        }

        var file = Data("openssh-key-v1\0".utf8)
        appendString(&file, Data("none".utf8))  // Cipher.
        appendString(&file, Data("none".utf8))  // KDF.
        appendString(&file, Data())  // KDF options.
        file.append(contentsOf: [0, 0, 0, 1])  // Number of keys.
        appendString(&file, publicBlob)
        appendString(&file, secret)

        let base64 = file.base64EncodedString()
        var lines: [String] = []
        var index = base64.startIndex
        while index < base64.endIndex {
            let end = base64.index(index, offsetBy: 70, limitedBy: base64.endIndex) ?? base64.endIndex
            lines.append(String(base64[index..<end]))
            index = end
        }
        return (["-----BEGIN OPENSSH PRIVATE KEY-----"] + lines + ["-----END OPENSSH PRIVATE KEY-----"])
            .joined(separator: "\n") + "\n"
    }

    private static func appendUInt32(_ data: inout Data, _ value: Int) {
        data.append(contentsOf: [UInt8(value >> 24 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
    }

    private static func appendString(_ data: inout Data, _ bytes: Data) {
        appendUInt32(&data, bytes.count)
        data.append(bytes)
    }

    /// Big-endian magnitude as an SSH mpint: no redundant leading zeros, plus
    /// one zero byte when the top bit is set so the value reads as positive.
    private static func appendMPInt(_ data: inout Data, _ magnitude: [UInt8]) {
        let trimmed = magnitude.drop { $0 == 0 }
        var bytes = Data()
        if let first = trimmed.first, first & 0x80 != 0 { bytes.append(0) }
        bytes.append(contentsOf: trimmed)
        appendString(&data, bytes)
    }
}
