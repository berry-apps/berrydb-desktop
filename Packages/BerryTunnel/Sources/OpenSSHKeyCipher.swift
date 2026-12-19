import CommonCrypto
import Crypto
import Foundation
import _CryptoExtras

/// A cipher that can protect the private section of an `openssh-key-v1`
/// file: the `ciphers` table of cipher.c in OpenSSH 10.6, which is what
/// `ssh-keygen -Z` accepts. Key and IV lengths, block sizes and tag lengths
/// are copied from that table. Each is checked against keys `ssh-keygen`
/// wrote (OpenSSHPrivateKeyFileTests).
struct OpenSSHKeyCipher: Sendable, Equatable {
    enum Mode: Sendable, Equatable {
        case none
        case aesCTR
        case aesCBC
        case tripleDESCBC
        case aesGCM
        case chaCha20Poly1305
    }

    let name: String
    let mode: Mode
    let keyLength: Int
    let ivLength: Int
    /// The private section is padded to a multiple of this.
    let blockSize: Int
    /// Authentication tag appended after the encrypted section.
    let tagLength: Int

    static let all: [OpenSSHKeyCipher] = [
        OpenSSHKeyCipher(name: "3des-cbc", mode: .tripleDESCBC, keyLength: 24, ivLength: 8, blockSize: 8, tagLength: 0),
        OpenSSHKeyCipher(name: "aes128-cbc", mode: .aesCBC, keyLength: 16, ivLength: 16, blockSize: 16, tagLength: 0),
        OpenSSHKeyCipher(name: "aes192-cbc", mode: .aesCBC, keyLength: 24, ivLength: 16, blockSize: 16, tagLength: 0),
        OpenSSHKeyCipher(name: "aes256-cbc", mode: .aesCBC, keyLength: 32, ivLength: 16, blockSize: 16, tagLength: 0),
        OpenSSHKeyCipher(name: "aes128-ctr", mode: .aesCTR, keyLength: 16, ivLength: 16, blockSize: 16, tagLength: 0),
        OpenSSHKeyCipher(name: "aes192-ctr", mode: .aesCTR, keyLength: 24, ivLength: 16, blockSize: 16, tagLength: 0),
        OpenSSHKeyCipher(name: "aes256-ctr", mode: .aesCTR, keyLength: 32, ivLength: 16, blockSize: 16, tagLength: 0),
        OpenSSHKeyCipher(
            name: "aes128-gcm@openssh.com", mode: .aesGCM, keyLength: 16, ivLength: 12, blockSize: 16, tagLength: 16),
        OpenSSHKeyCipher(
            name: "aes256-gcm@openssh.com", mode: .aesGCM, keyLength: 32, ivLength: 12, blockSize: 16, tagLength: 16),
        // Two 256-bit keys, the second for packet lengths, which key files do not have.
        OpenSSHKeyCipher(
            name: "chacha20-poly1305@openssh.com", mode: .chaCha20Poly1305, keyLength: 64, ivLength: 0,
            blockSize: 8, tagLength: 16),
        OpenSSHKeyCipher(name: "none", mode: .none, keyLength: 0, ivLength: 0, blockSize: 8, tagLength: 0),
    ]

    static func named(_ name: String) -> OpenSSHKeyCipher? {
        all.first { $0.name == name }
    }

    /// Decrypts `ciphertext` (a whole number of blocks, checked by the
    /// caller) with the KDF output `keyAndIV`: the key, then the IV.
    /// An authentication tag that does not verify means the passphrase
    /// derived the wrong key.
    func decrypt(
        _ ciphertext: UnsafeRawBufferPointer, tag: UnsafeRawBufferPointer, keyAndIV: UnsafeRawBufferPointer
    ) throws -> SecretBytes {
        precondition(keyAndIV.count == keyLength + ivLength && tag.count == tagLength)
        let key = UnsafeRawBufferPointer(rebasing: keyAndIV[0..<keyLength])
        let iv = UnsafeRawBufferPointer(rebasing: keyAndIV[keyLength...])
        switch mode {
        case .none:
            return SecretBytes(copying: ciphertext)
        case .aesCBC:
            return try Self.cbcDecrypt(CCAlgorithm(kCCAlgorithmAES), ciphertext, key: key, iv: iv)
        case .tripleDESCBC:
            return try Self.cbcDecrypt(CCAlgorithm(kCCAlgorithm3DES), ciphertext, key: key, iv: iv)
        case .aesCTR:
            return try Self.ctrDecrypt(ciphertext, key: key, iv: iv)
        case .aesGCM:
            return try Self.gcmDecrypt(ciphertext, tag: tag, key: key, iv: iv)
        case .chaCha20Poly1305:
            return try Self.chaChaPolyDecrypt(ciphertext, tag: tag, key: key)
        }
    }

    // MARK: Block modes (CommonCrypto)

    /// CBC without padding removal: the private section carries its own
    /// 1, 2, 3, ... padding, checked after decryption.
    private static func cbcDecrypt(
        _ algorithm: CCAlgorithm, _ ciphertext: UnsafeRawBufferPointer,
        key: UnsafeRawBufferPointer, iv: UnsafeRawBufferPointer
    ) throws -> SecretBytes {
        try SecretBytes(count: ciphertext.count) { output in
            var produced = 0
            let status = CCCrypt(
                CCOperation(kCCDecrypt), algorithm, CCOptions(0),
                key.baseAddress, key.count, iv.baseAddress,
                ciphertext.baseAddress, ciphertext.count, output.baseAddress, output.count, &produced)
            guard status == kCCSuccess, produced == ciphertext.count else { throw SSHKeyError.malformed }
        }
    }

    /// CTR as OpenSSH runs it: the IV is a 128-bit big-endian counter that
    /// increments across its whole width (`aesctr_inc` in cipher-aesctr.c;
    /// OpenSSL's CTR mode behaves the same). The keystream is the counter
    /// blocks encrypted with AES in ECB mode, which states the increment
    /// explicitly instead of depending on how CommonCrypto's CTR mode
    /// carries between the two 64-bit halves.
    private static func ctrDecrypt(
        _ ciphertext: UnsafeRawBufferPointer, key: UnsafeRawBufferPointer, iv: UnsafeRawBufferPointer
    ) throws -> SecretBytes {
        let blockLength = kCCBlockSizeAES128
        let blocks = (ciphertext.count + blockLength - 1) / blockLength
        let keystream = try SecretBytes(count: blocks * blockLength) { stream in
            var counter = [UInt8](iv)
            defer { wipe(&counter) }
            for block in 0..<blocks {
                UnsafeMutableRawBufferPointer(rebasing: stream[(block * blockLength)..<((block + 1) * blockLength)])
                    .copyBytes(from: counter)
                for index in stride(from: blockLength - 1, through: 0, by: -1) {
                    counter[index] &+= 1
                    if counter[index] != 0 { break }
                }
            }
            var produced = 0
            let status = CCCrypt(
                CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                key.baseAddress, key.count, nil,
                stream.baseAddress, stream.count, stream.baseAddress, stream.count, &produced)
            guard status == kCCSuccess, produced == stream.count else { throw SSHKeyError.malformed }
        }
        return keystream.withUnsafeBytes { stream in
            SecretBytes(count: ciphertext.count) { output in
                for index in 0..<ciphertext.count {
                    output[index] = ciphertext[index] ^ stream[index]
                }
            }
        }
    }

    // MARK: AEAD modes

    /// AES-GCM as RFC 5647 and OpenSSH use it, with no additional data: the
    /// nonce is the 12-byte IV from the KDF, used unchanged for the first
    /// (and, in a key file, only) message (`EVP_CTRL_GCM_IV_GEN` in cipher.c
    /// increments it only after use), and the 16-byte tag follows the
    /// ciphertext.
    private static func gcmDecrypt(
        _ ciphertext: UnsafeRawBufferPointer, tag: UnsafeRawBufferPointer,
        key: UnsafeRawBufferPointer, iv: UnsafeRawBufferPointer
    ) throws -> SecretBytes {
        let box: AES.GCM.SealedBox
        do {
            box = try AES.GCM.SealedBox(nonce: try AES.GCM.Nonce(data: iv), ciphertext: ciphertext, tag: tag)
        } catch {
            throw SSHKeyError.malformed
        }
        var plaintext: Data
        do {
            plaintext = try AES.GCM.open(box, using: SymmetricKey(data: key))
        } catch {
            throw SSHKeyError.wrongPassphrase
        }
        defer { wipe(&plaintext) }
        return plaintext.withUnsafeBytes { SecretBytes(copying: $0) }
    }

    /// chacha20-poly1305@openssh.com with packet sequence number 0 and no
    /// length header, as `chachapoly_crypt` in cipher-chachapoly.c runs it
    /// for a key file (the construction is specified in
    /// https://datatracker.ietf.org/doc/draft-ietf-sshm-chacha20-poly1305/):
    ///
    /// - the main key is the first 32 bytes of the KDF output;
    /// - the Poly1305 key is the first 32 bytes of ChaCha20 keystream block 0;
    /// - the tag is Poly1305 over the ciphertext alone, and is checked first;
    /// - the plaintext is the ciphertext XOR the keystream from block 1 on.
    ///
    /// OpenSSH uses ChaCha20 with a 64-bit nonce and a 64-bit block counter
    /// (the sequence number is the nonce). With sequence number 0 its state
    /// words 12 to 15 are (counter, 0, 0, 0), the same as RFC 8439's 32-bit
    /// counter with an all-zero 96-bit nonce, so swift-crypto's
    /// `Insecure.ChaCha20CTR` produces the same keystream for any key file
    /// shorter than 256 GiB.
    private static func chaChaPolyDecrypt(
        _ ciphertext: UnsafeRawBufferPointer, tag: UnsafeRawBufferPointer, key: UnsafeRawBufferPointer
    ) throws -> SecretBytes {
        let mainKey = SymmetricKey(data: UnsafeRawBufferPointer(rebasing: key[0..<32]))
        do {
            let nonce = try Insecure.ChaCha20CTR.Nonce(data: [UInt8](repeating: 0, count: 12))
            var polyKey = try Insecure.ChaCha20CTR.encrypt(
                [UInt8](repeating: 0, count: Poly1305.keyLength), using: mainKey,
                counter: try .init(offset: 0), nonce: nonce)
            defer { wipe(&polyKey) }
            let expected = polyKey.withUnsafeBytes { Poly1305.tag(for: ciphertext, key: $0) }
            guard expected.withUnsafeBytes({ constantTimeEqual($0, tag) }) else {
                throw SSHKeyError.wrongPassphrase
            }
            var plaintext = try Insecure.ChaCha20CTR.encrypt(
                ciphertext, using: mainKey, counter: try .init(offset: 1), nonce: nonce)
            defer { wipe(&plaintext) }
            return plaintext.withUnsafeBytes { SecretBytes(copying: $0) }
        } catch let error as SSHKeyError {
            throw error
        } catch {
            throw SSHKeyError.malformed
        }
    }
}
