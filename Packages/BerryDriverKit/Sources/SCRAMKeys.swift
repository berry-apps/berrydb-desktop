import CryptoKit
import Foundation

/// The keys SCRAM derives from a password (RFC 5802 section 3): what a client
/// proves that it knows, and what a server stores instead of the password.
package struct SCRAMKeys: Sendable {
    package let clientKey: Data
    package let storedKey: Data
    package let serverKey: Data

    /// `password` is already prepared for the mechanism.
    package init<Hash: HashFunction>(password: String, salt: Data, iterations: Int, hash: Hash.Type) {
        let salted = Self.pbkdf2(password: Data(password.utf8), salt: salt, iterations: iterations, hash: hash)
        clientKey = Self.hmac(key: salted, data: Data("Client Key".utf8), hash: hash)
        storedKey = Data(Hash.hash(data: clientKey))
        serverKey = Self.hmac(key: salted, data: Data("Server Key".utf8), hash: hash)
    }

    package static func hmac<Hash: HashFunction>(key: Data, data: Data, hash: Hash.Type) -> Data {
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
        var round = 1
        while round < iterations {
            u = Data(HMAC<Hash>.authenticationCode(for: u, using: key))
            for (index, byte) in u.enumerated() { result[index] ^= byte }
            round += 1
        }
        return Data(result)
    }
}
