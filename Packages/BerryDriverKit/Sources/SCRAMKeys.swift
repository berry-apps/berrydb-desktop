import CryptoKit
import Foundation

/// The keys SCRAM derives from a password (RFC 5802 section 3): what a client
/// proves that it knows, and what a server stores instead of the password.
package struct SCRAMKeys: Sendable {
    package let clientKey: Data
    package let storedKey: Data
    package let serverKey: Data

    /// The most that is calculated: it takes about two seconds (Apple silicon,
    /// optimized build). PostgreSQL uses 4096 and MongoDB 15,000 unless they
    /// are set to another number
    /// (https://www.postgresql.org/docs/current/runtime-config-connection.html#GUC-SCRAM-ITERATIONS,
    /// https://www.mongodb.com/docs/manual/reference/parameters/#mongodb-parameter-param.scramSHA256IterationCount).
    package static let maximumIterations = 1_000_000

    /// Refuses a number of iterations above the maximum. For the moment a
    /// server names it, before a password is asked for or used.
    package static func requireAccepted(iterations: Int) throws {
        guard iterations <= maximumIterations else { throw DriverError.tooManyIterations(iterations) }
    }

    /// `password` is already prepared for the mechanism. Ends with a
    /// `CancellationError` when the task is cancelled.
    package init<Hash: HashFunction>(password: String, salt: Data, iterations: Int, hash: Hash.Type) throws {
        try Self.requireAccepted(iterations: iterations)
        let salted = try Self.pbkdf2(password: Data(password.utf8), salt: salt, iterations: iterations, hash: hash)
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
    ) throws -> Data {
        let key = SymmetricKey(data: password)
        var u = Data(HMAC<Hash>.authenticationCode(for: salt + Data([0, 0, 0, 1]), using: key))
        var result = [UInt8](u)
        var round = 1
        while round < iterations {
            // About every two milliseconds.
            if round % 1024 == 0 { try Task.checkCancellation() }
            u = Data(HMAC<Hash>.authenticationCode(for: u, using: key))
            for (index, byte) in u.enumerated() { result[index] ^= byte }
            round += 1
        }
        return Data(result)
    }
}
