import CommonCrypto
import Crypto
import Foundation

/// Decryption of password-protected PEM private keys, using only system
/// primitives (CommonCrypto for the ciphers, CryptoKit for MD5).
///
/// It is done in-process because the App Sandbox blocks launching
/// `ssh-keygen` and writing the executable helper script it would need to
/// read a passphrase. The two encrypted containers below are the ones OpenSSL
/// and `ssh-keygen -m PEM` / `-m PKCS8` write.
enum PEMDecryption {
    private enum Cipher {
        case aes(keyLength: Int)
        case tripleDES

        var algorithm: CCAlgorithm {
            switch self {
            case .aes: return CCAlgorithm(kCCAlgorithmAES)
            case .tripleDES: return CCAlgorithm(kCCAlgorithm3DES)
            }
        }

        var keyLength: Int {
            switch self {
            case .aes(let length): return length
            case .tripleDES: return kCCKeySize3DES
            }
        }

        var blockLength: Int {
            switch self {
            case .aes: return kCCBlockSizeAES128
            case .tripleDES: return kCCBlockSize3DES
            }
        }
    }

    // MARK: Legacy PEM (Proc-Type / DEK-Info headers)

    /// Decrypts the body of a `Proc-Type: 4,ENCRYPTED` PEM block.
    ///
    /// The key is derived with OpenSSL's `EVP_BytesToKey`: MD5, one
    /// iteration, salt = first 8 bytes of the IV
    /// (https://docs.openssl.org/3.0/man3/EVP_BytesToKey/ and the DEK-Info
    /// rules in RFC 1421 section 4.6.1.1).
    static func decryptLegacy(
        ciphertext: [UInt8], dekInfo: String, passphrase: String
    ) throws -> [UInt8] {
        let parts = dekInfo.split(separator: ",", maxSplits: 1).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard parts.count == 2 else { throw PEMPrivateKey.Error.malformed }
        let cipher: Cipher
        switch parts[0].uppercased() {
        case "AES-128-CBC": cipher = .aes(keyLength: 16)
        case "AES-192-CBC": cipher = .aes(keyLength: 24)
        case "AES-256-CBC": cipher = .aes(keyLength: 32)
        case "DES-EDE3-CBC": cipher = .tripleDES
        default:
            throw PEMPrivateKey.Error.unsupported(
                "PEM cipher \(parts[0]) is not supported. \(PEMPrivateKey.conversionHint)")
        }
        guard let iv = hexBytes(parts[1]), iv.count == cipher.blockLength else {
            throw PEMPrivateKey.Error.malformed
        }
        var passphraseBytes = Array(passphrase.utf8)
        defer { wipe(&passphraseBytes) }
        var key = evpBytesToKey(passphrase: passphraseBytes, salt: Array(iv[0..<8]), length: cipher.keyLength)
        defer { wipe(&key) }
        return try cbcDecrypt(cipher, key: key, iv: iv, ciphertext: ciphertext)
    }

    private static func evpBytesToKey(passphrase: [UInt8], salt: [UInt8], length: Int) -> [UInt8] {
        var derived: [UInt8] = []
        var previous: [UInt8] = []
        while derived.count < length {
            previous = Array(Insecure.MD5.hash(data: previous + passphrase + salt))
            derived += previous
        }
        wipe(&previous)
        return Array(derived[0..<length])
    }

    // MARK: PKCS#8 EncryptedPrivateKeyInfo (PBES2)

    /// Decrypts a `BEGIN ENCRYPTED PRIVATE KEY` body and returns the PKCS#8
    /// PrivateKeyInfo DER. Structure per RFC 5208 section 6 (EncryptedPrivateKeyInfo)
    /// and RFC 8018 appendix A.4 (PBES2-params, PBKDF2-params).
    static func decryptPBES2(_ der: [UInt8], passphrase: String) throws -> [UInt8] {
        do {
            var root = DERReader(der)
            var info = try root.readSequence()
            guard root.isAtEnd else { throw DERReader.Malformed() }
            var algorithm = try info.readSequence()
            let ciphertext = try info.readOctetString()
            guard info.isAtEnd else { throw DERReader.Malformed() }

            let scheme = try algorithm.readObjectIdentifier()
            guard scheme == OID.pbes2 else {
                throw PEMPrivateKey.Error.unsupported(
                    "This key uses an older password-based encryption scheme. \(PEMPrivateKey.conversionHint)")
            }
            var params = try algorithm.readSequence()
            guard algorithm.isAtEnd else { throw DERReader.Malformed() }

            var kdf = try params.readSequence()
            var encryption = try params.readSequence()
            guard params.isAtEnd else { throw DERReader.Malformed() }

            guard try kdf.readObjectIdentifier() == OID.pbkdf2 else {
                throw PEMPrivateKey.Error.unsupported(
                    "This key derives its password key with scrypt or another unsupported function. "
                        + PEMPrivateKey.conversionHint)
            }
            var kdfParams = try kdf.readSequence()
            guard kdf.isAtEnd else { throw DERReader.Malformed() }
            let salt = try kdfParams.readOctetString()
            let iterations = try kdfParams.readSmallInteger()
            // Real tools write far fewer (OpenSSL's default is 2048, ssh-keygen
            // writes 2048); the bound limits how long a hostile key file can
            // stall the connect.
            guard iterations >= 1, iterations <= 2_000_000 else { throw DERReader.Malformed() }
            var declaredKeyLength: Int?
            if kdfParams.nextTag == DERReader.Tag.integer {
                declaredKeyLength = try kdfParams.readSmallInteger()
            }
            var prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1)  // RFC 8018 A.2: the default PRF.
            if kdfParams.nextTag == DERReader.Tag.sequence {
                var prfIdentifier = try kdfParams.readSequence()
                let oid = try prfIdentifier.readObjectIdentifier()
                if oid == OID.hmacWithSHA256 {
                    prf = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256)
                } else if oid != OID.hmacWithSHA1 {
                    throw PEMPrivateKey.Error.unsupported(
                        "This key uses an unsupported PBKDF2 hash. \(PEMPrivateKey.conversionHint)")
                }
            }
            guard kdfParams.isAtEnd else { throw DERReader.Malformed() }

            let cipherOID = try encryption.readObjectIdentifier()
            let cipher: Cipher
            switch cipherOID {
            case OID.aes128CBC: cipher = .aes(keyLength: 16)
            case OID.aes192CBC: cipher = .aes(keyLength: 24)
            case OID.aes256CBC: cipher = .aes(keyLength: 32)
            case OID.desEDE3CBC: cipher = .tripleDES
            default:
                throw PEMPrivateKey.Error.unsupported(
                    "This key uses an unsupported cipher. \(PEMPrivateKey.conversionHint)")
            }
            let iv = try encryption.readOctetString()
            guard encryption.isAtEnd, iv.count == cipher.blockLength else { throw DERReader.Malformed() }
            if let declared = declaredKeyLength, declared != cipher.keyLength { throw DERReader.Malformed() }

            var key = [UInt8](repeating: 0, count: cipher.keyLength)
            defer { wipe(&key) }
            var passphraseBytes = Array(passphrase.utf8)
            defer { wipe(&passphraseBytes) }
            let status = passphraseBytes.withUnsafeBufferPointer { pass in
                salt.withUnsafeBufferPointer { saltBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pass.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: Int8.self) },
                        pass.count, saltBytes.baseAddress, saltBytes.count, prf,
                        UInt32(iterations), &key, key.count)
                }
            }
            guard status == kCCSuccess else { throw DERReader.Malformed() }
            return try cbcDecrypt(cipher, key: key, iv: iv, ciphertext: ciphertext)
        } catch is DERReader.Malformed {
            throw PEMPrivateKey.Error.malformed
        }
    }

    // MARK: Shared

    /// CBC decryption with PKCS#7 padding. A padding failure is the usual
    /// symptom of a wrong passphrase, so it is reported as one.
    private static func cbcDecrypt(
        _ cipher: Cipher, key: [UInt8], iv: [UInt8], ciphertext: [UInt8]
    ) throws -> [UInt8] {
        guard !ciphertext.isEmpty, ciphertext.count % cipher.blockLength == 0 else {
            throw PEMPrivateKey.Error.malformed
        }
        var output = [UInt8](repeating: 0, count: ciphertext.count + cipher.blockLength)
        var produced = 0
        let status = CCCrypt(
            CCOperation(kCCDecrypt), cipher.algorithm, CCOptions(kCCOptionPKCS7Padding),
            key, key.count, iv, ciphertext, ciphertext.count, &output, output.count, &produced)
        guard status == kCCSuccess else {
            wipe(&output)
            throw PEMPrivateKey.Error.wrongPassphrase
        }
        let result = Array(output[0..<produced])
        wipe(&output)
        return result
    }

    private static func hexBytes(_ string: String) -> [UInt8]? {
        let characters = Array(string.utf8)
        guard characters.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(characters.count / 2)
        for index in stride(from: 0, to: characters.count, by: 2) {
            guard let high = nibble(characters[index]), let low = nibble(characters[index + 1]) else { return nil }
            bytes.append(high << 4 | low)
        }
        return bytes
    }

    private static func nibble(_ character: UInt8) -> UInt8? {
        switch character {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return character - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return character - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return character - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}

/// Overwrites a secret buffer. Best effort: the optimizer may drop writes to
/// memory that is never read again, so `withUnsafeMutableBytes` and
/// `memset_s` (which the C standard guarantees is not elided) are used.
func wipe(_ bytes: inout [UInt8]) {
    bytes.withUnsafeMutableBytes { buffer in
        if let base = buffer.baseAddress { _ = memset_s(base, buffer.count, 0, buffer.count) }
    }
}
