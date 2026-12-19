import Crypto
import Foundation
import Testing

@testable import BerryTunnel

/// The bcrypt_pbkdf sources are copied from OpenSSH and must stay byte for
/// byte what upstream released; Sources/CBcryptPBKDF/README.md records where
/// each came from.
@Suite("Vendored bcrypt_pbkdf")
struct VendoredBcryptTests {
    /// OpenSSH 10.6p2 (tag V_10_6_P2, commit d449e662b6b8b8cb20e852d8084c269af1c5e8f1).
    static let upstreamSHA256 = [
        "bcrypt_pbkdf.c": "37eb9b8c19d1090a144fcd601360038a56d5379a8f51d0f7d091d74a727a5e4c",
        "blowfish.c": "c1ce17befab237bb2e360dd0cf58f0123f27ac4d2458b8db4cc27775c9db403c",
        "blf.h": "8c110caed5a31a330c8f60d942e9a4fbf42860ec575484c5ad509379d09379f6",
    ]

    @Test func sourcesMatchTheUpstreamRelease() throws {
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CBcryptPBKDF")
        for (name, expected) in Self.upstreamSHA256 {
            let contents = try Data(contentsOf: directory.appendingPathComponent(name))
            let digest = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
            #expect(digest == expected, "\(name) differs from the OpenSSH release")
        }
    }

    @Test func derivesTheRequestedLength() throws {
        let key = try BcryptPBKDF.deriveKey(
            passphrase: Array("test-only".utf8), salt: [UInt8](repeating: 7, count: 16), length: 48, rounds: 2)
        #expect(key.count == 48)
        let again = try BcryptPBKDF.deriveKey(
            passphrase: Array("test-only".utf8), salt: [UInt8](repeating: 7, count: 16), length: 48, rounds: 2)
        #expect(key == again)
        let otherSalt = try BcryptPBKDF.deriveKey(
            passphrase: Array("test-only".utf8), salt: [UInt8](repeating: 8, count: 16), length: 48, rounds: 2)
        #expect(key != otherSalt)
    }

    /// The arguments bcrypt_pbkdf.c itself refuses ("nothing crazy").
    @Test func refusesArgumentsOutOfRange() {
        let salt = [UInt8](repeating: 1, count: 16)
        #expect(throws: SSHKeyError.malformed) {
            _ = try BcryptPBKDF.deriveKey(passphrase: Array("p".utf8), salt: salt, length: 32, rounds: 0)
        }
        #expect(throws: SSHKeyError.malformed) {
            _ = try BcryptPBKDF.deriveKey(passphrase: Array("p".utf8), salt: [], length: 32, rounds: 1)
        }
        #expect(throws: SSHKeyError.malformed) {
            _ = try BcryptPBKDF.deriveKey(passphrase: Array("p".utf8), salt: salt, length: 1025, rounds: 1)
        }
        #expect(throws: SSHKeyError.passphraseRequired) {
            _ = try BcryptPBKDF.deriveKey(passphrase: [], salt: salt, length: 32, rounds: 1)
        }
        #expect(throws: SSHKeyError.kdfRoundsAboveLimit(BcryptPBKDF.maximumRounds + 1)) {
            _ = try BcryptPBKDF.deriveKey(passphrase: Array("p".utf8), salt: salt, length: 32, rounds: BcryptPBKDF.maximumRounds + 1)
        }
    }
}
