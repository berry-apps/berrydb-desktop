@preconcurrency import Citadel
import Crypto
import Foundation

/// Reads the classic PEM private-key containers (PKCS#1, SEC1, PKCS#8, and
/// their encrypted forms) inside the process.
///
/// Citadel reads only the OpenSSH key format, and the App Sandbox does not
/// allow launching `ssh-keygen` to convert. Parsing is done here with a
/// bounds-checked DER reader; the passphrase is used only in this process
/// and is never passed on as an argument, environment variable or file.
///
/// Formats: RFC 8017 appendix A.1.2 (PKCS#1 RSAPrivateKey), RFC 5915
/// (SEC1 ECPrivateKey), RFC 5208 / RFC 5958 (PKCS#8), RFC 8410 (Ed25519).
enum PEMPrivateKey {
    enum ParsedKey {
        case rsa(Insecure.RSA.PrivateKey)
        case ed25519(Curve25519.Signing.PrivateKey)
        case ecdsa(OpenSSHECDSAKey.Key)
    }

    enum Error: Swift.Error, Equatable {
        case wrongPassphrase
        case unsupported(String)
        case malformed
    }

    static let conversionHint = "Convert it with `ssh-keygen -p -o -f <key>` and select that file again."

    static func parse(pem: String, passphrase: String?) throws -> ParsedKey {
        var block = try PEMArmor.decode(pem)
        // Wiped through the variables that own the storage, never through a copy of them.
        defer { wipe(&block.der) }
        var decrypted: [UInt8] = []
        defer { wipe(&decrypted) }
        var encrypted = false

        switch block.label {
        case "ENCRYPTED PRIVATE KEY":
            guard let passphrase, !passphrase.isEmpty else { throw Error.wrongPassphrase }
            decrypted = try PEMDecryption.decryptPBES2(block.der, passphrase: passphrase)
            encrypted = true
        case "RSA PRIVATE KEY", "EC PRIVATE KEY":
            if let procType = block.headers["Proc-Type"], procType.hasSuffix("ENCRYPTED") {
                guard let passphrase, !passphrase.isEmpty else { throw Error.wrongPassphrase }
                guard let dekInfo = block.headers["DEK-Info"] else { throw Error.malformed }
                decrypted = try PEMDecryption.decryptLegacy(ciphertext: block.der, dekInfo: dekInfo, passphrase: passphrase)
                encrypted = true
            }
        case "PRIVATE KEY":
            break
        default:
            throw Error.unsupported("\(block.label.capitalized) keys are not supported. Use an RSA, ECDSA or Ed25519 key.")
        }

        do {
            switch block.label {
            case "RSA PRIVATE KEY": return try rsaKey(pkcs1: encrypted ? decrypted : block.der)
            case "EC PRIVATE KEY": return try ecKey(sec1: encrypted ? decrypted : block.der, curve: nil)
            default: return try pkcs8Key(encrypted ? decrypted : block.der)
            }
        } catch is DERReader.Malformed {
            // After decryption with a wrong passphrase the padding can still
            // check out by chance (about 1 in 256), leaving only garbage.
            throw encrypted ? Error.wrongPassphrase : Error.malformed
        } catch Error.malformed where encrypted {
            throw Error.wrongPassphrase
        }
    }

    // MARK: PKCS#8

    private static func pkcs8Key(_ der: [UInt8]) throws -> ParsedKey {
        var root = DERReader(der)
        var info = try root.readSequence()
        guard root.isAtEnd else { throw DERReader.Malformed() }
        // 0 is PrivateKeyInfo (RFC 5208), 1 is OneAsymmetricKey (RFC 5958).
        guard try info.readSmallInteger() <= 1 else { throw DERReader.Malformed() }
        var algorithm = try info.readSequence()
        var inner = try info.readOctetString()
        defer { wipe(&inner) }
        // Only the optional attributes `[0]` and public key `[1]` may follow (RFC 5958 section 2).
        if info.nextTag == DERReader.Tag.context0 { _ = try info.read(tag: DERReader.Tag.context0) }
        if info.nextTag == DERReader.Tag.publicKeyImplicit { _ = try info.read(tag: DERReader.Tag.publicKeyImplicit) }
        guard info.isAtEnd else { throw DERReader.Malformed() }
        let oid = try algorithm.readObjectIdentifier()

        switch oid {
        case OID.rsaEncryption:
            // RFC 8017 appendix A.1: the parameters are an explicit NULL.
            if algorithm.nextTag == DERReader.Tag.null {
                guard try algorithm.read(tag: DERReader.Tag.null).isEmpty else { throw DERReader.Malformed() }
            }
            guard algorithm.isAtEnd else { throw DERReader.Malformed() }
            return try rsaKey(pkcs1: inner)
        case OID.ecPublicKey:
            // The curve is the algorithm parameter (RFC 5480 section 2.1.1).
            let curve = try readCurve(&algorithm)
            guard algorithm.isAtEnd else { throw DERReader.Malformed() }
            return try ecKey(sec1: inner, curve: curve)
        case OID.ed25519:
            // RFC 8410 section 7: CurvePrivateKey is an OCTET STRING holding the 32-byte seed.
            guard algorithm.isAtEnd else { throw DERReader.Malformed() }  // RFC 8410: parameters absent.
            var reader = DERReader(inner)
            var seed = try reader.readOctetString()
            defer { wipe(&seed) }
            guard reader.isAtEnd, seed.count == 32 else { throw DERReader.Malformed() }
            return .ed25519(try Curve25519.Signing.PrivateKey(rawRepresentation: seed))
        default:
            throw Error.unsupported("This key type is not supported. Use an RSA, ECDSA or Ed25519 key.")
        }
    }

    // MARK: PKCS#1 RSA

    private static func rsaKey(pkcs1 der: [UInt8]) throws -> ParsedKey {
        var root = DERReader(der)
        var key = try root.readSequence()
        guard root.isAtEnd else { throw DERReader.Malformed() }
        // Version 0 is the two-prime form; 1 (multi-prime) has extra fields Citadel cannot use.
        guard try key.readSmallInteger() == 0 else {
            throw Error.unsupported("Multi-prime RSA keys are not supported.")
        }
        var components = OpenSSHKeyEncoding.RSAComponents(
            modulus: try key.readUnsignedInteger(),
            publicExponent: try key.readUnsignedInteger(),
            privateExponent: try key.readUnsignedInteger(),
            prime1: try key.readUnsignedInteger(),
            prime2: try key.readUnsignedInteger(),
            coefficient: [])
        _ = try key.readUnsignedInteger()  // d mod (p-1)
        _ = try key.readUnsignedInteger()  // d mod (q-1)
        components.coefficient = try key.readUnsignedInteger()  // q^-1 mod p
        guard key.isAtEnd else { throw DERReader.Malformed() }
        defer {
            wipe(&components.privateExponent)
            wipe(&components.prime1)
            wipe(&components.prime2)
            wipe(&components.coefficient)
        }

        var file = OpenSSHKeyEncoding.rsaPrivateKeyFile(components)
        defer { file = "" }
        do {
            return .rsa(try Insecure.RSA.PrivateKey(sshRsa: file, decryptionKey: nil))
        } catch {
            throw Error.malformed
        }
    }

    // MARK: SEC1 EC

    private struct Curve {
        let oid: [UInt8]
        /// True when the file spelled the curve out as explicit parameters
        /// instead of naming it, so the match was made by field size only.
        let isExplicit: Bool
    }

    /// Reads ECParameters (RFC 5480 section 2.1.1): a named-curve OID, or the
    /// explicit form that macOS's `ssh-keygen` writes (verified with
    /// OpenSSH 10.5p1 built against LibreSSL 3.3.6: its `-m PEM` and `-m PKCS8`
    /// EC keys carry explicit parameters). An explicit curve is identified by the size of its field
    /// prime; the caller then checks the stored public point to confirm it.
    private static func readCurve(_ reader: inout DERReader) throws -> Curve {
        if reader.nextTag == DERReader.Tag.objectIdentifier {
            return Curve(oid: try reader.readObjectIdentifier(), isExplicit: false)
        }
        var parameters = try reader.readSequence()
        guard try parameters.readSmallInteger() == 1 else { throw DERReader.Malformed() }
        var field = try parameters.readSequence()
        _ = try field.readObjectIdentifier()  // prime-field
        let prime = try field.readUnsignedInteger()
        switch prime.count {
        case 32: return Curve(oid: OID.secp256r1, isExplicit: true)
        case 48: return Curve(oid: OID.secp384r1, isExplicit: true)
        case 66: return Curve(oid: OID.secp521r1, isExplicit: true)
        default: throw Error.unsupported("This elliptic curve is not supported. Use a NIST P-256, P-384 or P-521 key.")
        }
    }

    /// Reads an RFC 5915 ECPrivateKey. Inside PKCS#8 the curve comes from the
    /// algorithm identifier and is passed in; a bare SEC1 file names it in
    /// its own `[0]` parameters field.
    private static func ecKey(sec1 der: [UInt8], curve: Curve?) throws -> ParsedKey {
        var root = DERReader(der)
        var key = try root.readSequence()
        guard root.isAtEnd else { throw DERReader.Malformed() }
        guard try key.readSmallInteger() == 1 else { throw DERReader.Malformed() }
        var scalar = try key.readOctetString()
        defer { wipe(&scalar) }

        var resolved = curve
        if key.nextTag == DERReader.Tag.context0 {
            var parameters = DERReader(try key.read(tag: DERReader.Tag.context0))
            let named = try readCurve(&parameters)
            guard parameters.isAtEnd else { throw DERReader.Malformed() }
            if let curve, curve.oid != named.oid { throw DERReader.Malformed() }
            resolved = named
        }
        var publicPoint: [UInt8]?
        if key.nextTag == DERReader.Tag.context1 {
            var wrapper = DERReader(try key.read(tag: DERReader.Tag.context1))
            let bits = try wrapper.read(tag: DERReader.Tag.bitString)
            guard wrapper.isAtEnd, bits.first == 0 else { throw DERReader.Malformed() }
            publicPoint = Array(bits.dropFirst())
        }
        guard key.isAtEnd, let resolved else { throw DERReader.Malformed() }
        if resolved.isExplicit, publicPoint == nil {
            throw Error.unsupported("This elliptic curve key does not name its curve. \(conversionHint)")
        }

        // The scalar is a fixed-width big-endian value; some writers drop leading zeros.
        func padded(_ size: Int) throws -> [UInt8] {
            guard scalar.count <= size else { throw DERReader.Malformed() }
            return [UInt8](repeating: 0, count: size - scalar.count) + scalar
        }
        do {
            var raw: [UInt8]
            let parsed: OpenSSHECDSAKey.Key
            let point: Data
            switch resolved.oid {
            case OID.secp256r1:
                raw = try padded(32)
                let key = try P256.Signing.PrivateKey(rawRepresentation: raw)
                parsed = .p256(key)
                point = key.publicKey.x963Representation
            case OID.secp384r1:
                raw = try padded(48)
                let key = try P384.Signing.PrivateKey(rawRepresentation: raw)
                parsed = .p384(key)
                point = key.publicKey.x963Representation
            case OID.secp521r1:
                raw = try padded(66)
                let key = try P521.Signing.PrivateKey(rawRepresentation: raw)
                parsed = .p521(key)
                point = key.publicKey.x963Representation
            default:
                throw Error.unsupported("This elliptic curve is not supported. Use a NIST P-256, P-384 or P-521 key.")
            }
            wipe(&raw)
            // For explicit parameters this is what proves the curve really is the NIST one.
            if resolved.isExplicit, Data(publicPoint ?? []) != point { throw DERReader.Malformed() }
            return .ecdsa(parsed)
        } catch let error as Error {
            throw error
        } catch let error as DERReader.Malformed {
            throw error
        } catch {
            throw Error.malformed  // CryptoKit rejected the scalar.
        }
    }
}

/// PEM armor (RFC 7468): a BEGIN line, optional `Name: value` headers
/// (RFC 1421, used by the legacy encrypted form), a base64 body and an END line.
enum PEMArmor {
    struct Block {
        let label: String
        let headers: [String: String]
        var der: [UInt8]
    }

    static func decode(_ pem: String) throws -> Block {
        let lines = pem.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        // `openssl ecparam -genkey` writes an "EC PARAMETERS" block before the
        // key, so the first block whose label names a private key is the one to read.
        guard let start = lines.firstIndex(where: {
            $0.hasPrefix("-----BEGIN ") && $0.hasSuffix("PRIVATE KEY-----")
        }) else {
            throw PEMPrivateKey.Error.malformed
        }
        let label = String(lines[start].dropFirst("-----BEGIN ".count).dropLast("-----".count))
        guard let end = lines[(start + 1)...].firstIndex(of: "-----END \(label)-----") else {
            throw PEMPrivateKey.Error.malformed
        }

        var headers: [String: String] = [:]
        var body = lines[(start + 1)..<end]
        while let line = body.first, let colon = line.firstIndex(of: ":") {
            headers[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            body = body.dropFirst()
        }
        guard let der = Data(base64Encoded: body.joined()), !der.isEmpty else {
            throw PEMPrivateKey.Error.malformed
        }
        return Block(label: label, headers: headers, der: [UInt8](der))
    }
}
