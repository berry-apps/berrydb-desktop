import Foundation

/// Writes an RSA key as an unencrypted `openssh-key-v1` file.
///
/// Citadel can build an RSA private key only from an OpenSSH-format string:
/// its other public initializer takes BoringSSL `BIGNUM` pointers
/// (Sources/Citadel/Algorithms/RSA.swift at the pinned revision), and this
/// target cannot import BoringSSL. A decoded key is therefore re-expressed
/// in that format in memory and handed to Citadel's own parser; nothing is
/// written to disk. No upstream Citadel issue tracks a byte-based
/// initializer. Remove this type when BerryTunnel stops using Citadel, or
/// when Citadel gains such an initializer.
///
/// Layout: PROTOCOL.key in the OpenSSH source tree
/// (https://github.com/openssh/openssh-portable/blob/master/PROTOCOL.key);
/// the integer encoding is the SSH `mpint` of RFC 4251 section 5.
enum OpenSSHKeyEncoding {
    static func rsaPrivateKeyFile(_ key: SSHPrivateKey.RSAComponents) -> String {
        let keyType = Array("ssh-rsa".utf8)
        let publicBlob = SSHWire.string(keyType) + SSHWire.mpint(key.publicExponent) + SSHWire.mpint(key.modulus)

        var secret: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0]  // Two equal check words; zero is valid.
        defer { wipe(&secret) }
        secret += SSHWire.string(keyType)
        secret += SSHWire.mpint(key.modulus)
        secret += SSHWire.mpint(key.publicExponent)
        for component in [key.privateExponent, key.coefficient, key.prime1, key.prime2] {
            var encoded = component.withUnsafeBytes { SSHWire.mpint(Array($0)) }
            secret += encoded
            wipe(&encoded)
        }
        secret += SSHWire.string([])  // Comment.
        // With cipher "none" the block size is 8; padding is 1, 2, 3, ...
        var pad: UInt8 = 1
        while secret.count % 8 != 0 {
            secret.append(pad)
            pad += 1
        }

        var file = Array("openssh-key-v1\0".utf8)
        defer { wipe(&file) }
        file += SSHWire.string(Array("none".utf8))  // Cipher.
        file += SSHWire.string(Array("none".utf8))  // KDF.
        file += SSHWire.string([])  // KDF options.
        file += SSHWire.uint32(1)  // Number of keys.
        file += SSHWire.string(publicBlob)
        file += SSHWire.string(secret)

        // Citadel's parser takes a String, which cannot be wiped; it lives
        // only until the caller's parse returns.
        let base64 = file.withUnsafeMutableBytes { bytes in
            // The Data borrows `file` instead of copying it, so the only
            // copy of the key bytes is the one wiped when this returns.
            Data(bytesNoCopy: bytes.baseAddress!, count: bytes.count, deallocator: .none)
                .base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        }
        return OpenSSHPrivateKeyFile.beginMarker + "\n" + base64 + "\n" + OpenSSHPrivateKeyFile.endMarker + "\n"
    }
}
