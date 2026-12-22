import BerryDriverKit
import CryptoKit
import Foundation

/// The client side of a SCRAM conversation (RFC 5802) with the two hashes
/// MongoDB offers, SHA-256 (RFC 7677) and SHA-1. No networking:
/// `MongoWireClient` drives the `saslStart`/`saslContinue` round trips and
/// feeds the server's messages in here. `SCRAMTests` checks both hashes
/// against published conversations.
enum SCRAM {
    enum SCRAMError: Error, LocalizedError {
        case malformedServerMessage(String)
        case nonceMismatch
        case serverSignatureMismatch
        case iterationCountTooLow(Int)

        var errorDescription: String? {
            switch self {
            case .malformedServerMessage(let detail):
                return "Malformed SCRAM server message: \(detail)"
            case .nonceMismatch:
                return "SCRAM server nonce did not extend the client nonce"
            case .serverSignatureMismatch:
                return "SCRAM server signature verification failed"
            case .iterationCountTooLow(let count):
                return "The server asked for \(count) SCRAM iterations, fewer than the minimum of \(minimumIterations)"
            }
        }
    }

    /// The least a client may accept, which keeps a server in the middle
    /// from asking for a proof that is cheap to attack offline:
    /// https://github.com/mongodb/specifications/blob/master/source/auth/auth.md#scram-sha-256.
    static let minimumIterations = 4096

    static func generateNonce(byteCount: Int = 24) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        return Data(bytes).base64EncodedString()
    }

    /// `message` is the actual SASL payload bytes sent on the wire (GS2
    /// header `n,,` — no channel binding, no authzid — + the bare message);
    /// `messageBare` is kept separately because the auth-message hash later
    /// needs the bare form without the GS2 header.
    struct ClientFirst {
        let message: String
        let messageBare: String
        let nonce: String
    }

    static func clientFirst(username: String, nonce: String) -> ClientFirst {
        // RFC 5802 "saslname" escaping: '=' and ',' would otherwise
        // collide with the message's own field/value delimiters.
        let escaped = username
            .replacingOccurrences(of: "=", with: "=3D")
            .replacingOccurrences(of: ",", with: "=2C")
        let bare = "n=\(escaped),r=\(nonce)"
        return ClientFirst(message: "n,,\(bare)", messageBare: bare, nonce: nonce)
    }

    struct ServerFirst {
        let nonce: String
        let salt: Data
        let iterations: Int
        /// The raw server-first-message text, folded into the auth message
        /// hash verbatim (RFC 5802), not reconstructed from the parsed
        /// fields.
        let raw: String
    }

    static func parseServerFirst(_ message: String) throws -> ServerFirst {
        let fields = parseFields(message)
        guard let nonce = fields["r"] else { throw SCRAMError.malformedServerMessage("missing r=") }
        guard let saltB64 = fields["s"], let salt = Data(base64Encoded: saltB64) else {
            throw SCRAMError.malformedServerMessage("missing/invalid s=")
        }
        guard let iterString = fields["i"], let iterations = Int(iterString) else {
            throw SCRAMError.malformedServerMessage("missing/invalid i=")
        }
        guard iterations >= minimumIterations else { throw SCRAMError.iterationCountTooLow(iterations) }
        return ServerFirst(nonce: nonce, salt: salt, iterations: iterations, raw: message)
    }

    /// The password as `mechanism` derives its key from it.
    static func preparedPassword(
        _ password: String, username: String, mechanism: MongoAuthMechanism
    ) throws -> String {
        switch mechanism {
        case .scramSHA256:
            return try SASLprep.prepare(password)
        case .scramSHA1:
            // The protocol fixes this MD5 digest, a leftover of the
            // mechanism before SCRAM: the server stores its key derived
            // from it and accepts nothing else. Neither the user name nor
            // the password goes through SASLprep here:
            // https://github.com/mongodb/specifications/blob/master/source/auth/auth.md#scram-sha-1.
            let digest = Insecure.MD5.hash(data: Data("\(username):mongo:\(password)".utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
    }

    struct ClientFinal {
        let message: String
        let serverSignatureExpected: Data
    }

    /// Computes the client-final-message and the server signature this
    /// client independently expects back. `password` is already prepared
    /// for the mechanism (`preparedPassword`).
    static func clientFinal(
        password: String, clientFirst: ClientFirst, serverFirst: ServerFirst, mechanism: MongoAuthMechanism
    ) throws -> ClientFinal {
        switch mechanism {
        case .scramSHA256:
            return try clientFinal(password: password, clientFirst: clientFirst, serverFirst: serverFirst, hash: SHA256.self)
        case .scramSHA1:
            // SHA-1 is the hash the mechanism is defined with. It is used
            // only for a user that has no SCRAM-SHA-256 credential, or when
            // the connection names SCRAM-SHA-1.
            return try clientFinal(
                password: password, clientFirst: clientFirst, serverFirst: serverFirst, hash: Insecure.SHA1.self
            )
        }
    }

    private static func clientFinal<Hash: HashFunction>(
        password: String, clientFirst: ClientFirst, serverFirst: ServerFirst, hash: Hash.Type
    ) throws -> ClientFinal {
        // Compared as bytes: `String.hasPrefix` compares characters, which
        // a combining mark after the client's part would change.
        guard serverFirst.nonce.utf8.starts(with: clientFirst.nonce.utf8) else { throw SCRAMError.nonceMismatch }

        let saltedPassword = pbkdf2(
            password: Data(password.utf8), salt: serverFirst.salt, iterations: serverFirst.iterations, hash: hash
        )
        let clientKey = hmac(key: saltedPassword, data: Data("Client Key".utf8), hash: hash)
        let storedKey = Data(Hash.hash(data: clientKey))

        let channelBindingB64 = "biws" // base64("n,,") — no channel binding
        let finalWithoutProof = "c=\(channelBindingB64),r=\(serverFirst.nonce)"
        let authMessage = Data("\(clientFirst.messageBare),\(serverFirst.raw),\(finalWithoutProof)".utf8)

        let clientSignature = hmac(key: storedKey, data: authMessage, hash: hash)
        let clientProof = Data(zip(clientKey, clientSignature).map { $0 ^ $1 })

        let serverKey = hmac(key: saltedPassword, data: Data("Server Key".utf8), hash: hash)
        return ClientFinal(
            message: "\(finalWithoutProof),p=\(clientProof.base64EncodedString())",
            serverSignatureExpected: hmac(key: serverKey, data: authMessage, hash: hash)
        )
    }

    static func verifyServerFinal(_ message: String, expected: Data) throws {
        let fields = parseFields(message)
        guard let vB64 = fields["v"], let v = Data(base64Encoded: vB64) else {
            throw SCRAMError.malformedServerMessage("missing/invalid v=")
        }
        guard v == expected else { throw SCRAMError.serverSignatureMismatch }
    }

    // MARK: - Parsing

    private static func parseFields(_ message: String) -> [String: String] {
        var result: [String: String] = [:]
        for part in message.split(separator: ",") {
            guard let eq = part.firstIndex(of: "=") else { continue }
            result[String(part[part.startIndex..<eq])] = String(part[part.index(after: eq)...])
        }
        return result
    }

    // MARK: - Crypto primitives (CryptoKit — Apple platform framework, no vendored dependency)

    private static func hmac<Hash: HashFunction>(key: Data, data: Data, hash: Hash.Type) -> Data {
        Data(HMAC<Hash>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    /// PBKDF2 with HMAC (RFC 2898), which CryptoKit does not have. SCRAM
    /// asks for a key as long as the hash (`Hi` in RFC 5802 section 2.2),
    /// so the first block is all of it.
    private static func pbkdf2<Hash: HashFunction>(
        password: Data, salt: Data, iterations: Int, hash: Hash.Type
    ) -> Data {
        let key = SymmetricKey(data: password)
        var u = Data(HMAC<Hash>.authenticationCode(for: salt + Data([0, 0, 0, 1]), using: key))
        var result = [UInt8](u)
        for _ in 1..<iterations {
            u = Data(HMAC<Hash>.authenticationCode(for: u, using: key))
            for (index, byte) in u.enumerated() { result[index] ^= byte }
        }
        return Data(result)
    }
}
