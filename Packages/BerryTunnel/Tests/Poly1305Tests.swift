import Crypto
import Foundation
import Testing
import _CryptoExtras

@testable import BerryTunnel

/// Poly1305 as RFC 8439 section 2.5 defines it. The chacha20-poly1305 key
/// files are checked against ssh-keygen output in OpenSSHPrivateKeyFileTests;
/// these vectors pin the MAC itself, including the carry edge cases.
@Suite("Poly1305")
struct Poly1305Tests {
    private func bytes(_ hex: String) -> [UInt8] {
        let digits = hex.filter(\.isHexDigit)
        return stride(from: 0, to: digits.count, by: 2).map {
            let start = digits.index(digits.startIndex, offsetBy: $0)
            return UInt8(digits[start..<digits.index(start, offsetBy: 2)], radix: 16)!
        }
    }

    private func tag(_ message: [UInt8], key: [UInt8]) -> [UInt8] {
        message.withUnsafeBytes { message in
            key.withUnsafeBytes { key in Poly1305.tag(for: message, key: key) }
        }
    }

    /// RFC 8439 section 2.5.2.
    @Test func sectionTwoFiveTwoExample() {
        let key = bytes("85:d6:be:78:57:55:6d:33:7f:44:52:fe:42:d5:06:a8:01:03:80:8a:fb:0d:b2:fd:4a:bf:f6:af:41:49:f5:1b")
        let message = Array("Cryptographic Forum Research Group".utf8)
        #expect(tag(message, key: key) == bytes("a8:06:1d:c1:30:51:36:c6:c2:2b:8b:af:0c:01:27:a9"))
    }

    struct Vector: Sendable, CustomTestStringConvertible {
        let number: Int
        let key: String
        let message: String
        let tag: String
        var testDescription: String { "A.3 #\(number)" }
    }

    /// RFC 8439 appendix A.3, test vectors 1, 4 and 5 to 11 (2 and 3 use a
    /// 375-byte text and add no case the others miss).
    static let vectors: [Vector] = [
        Vector(number: 1, key: String(repeating: "00", count: 32), message: String(repeating: "00", count: 64),
               tag: String(repeating: "00", count: 16)),
        Vector(number: 4,
               key: "1c9240a5eb55d38af333888604f6b5f0473917c1402b80099dca5cbc207075c0",
               message: "2754776173206272696c6c69672c20616e642074686520736c6974687920746f"
                   + "7665730a446964206779726520616e642067696d626c6520696e2074686520776162653a0a"
                   + "416c6c206d696d737920776572652074686520626f726f676f7665732c0a416e6420746865"
                   + "206d6f6d65207261746873206f757467726162652e",
               tag: "4541669a7eaaee61e708dc7cbcc5eb62"),
        Vector(number: 5, key: "02" + String(repeating: "00", count: 31),
               message: String(repeating: "ff", count: 16), tag: "03" + String(repeating: "00", count: 15)),
        Vector(number: 6, key: "02" + String(repeating: "00", count: 15) + String(repeating: "ff", count: 16),
               message: "02" + String(repeating: "00", count: 15), tag: "03" + String(repeating: "00", count: 15)),
        Vector(number: 7, key: "01" + String(repeating: "00", count: 31),
               message: String(repeating: "ff", count: 16) + "f0" + String(repeating: "ff", count: 15)
                   + "11" + String(repeating: "00", count: 15),
               tag: "05" + String(repeating: "00", count: 15)),
        Vector(number: 8, key: "01" + String(repeating: "00", count: 31),
               message: String(repeating: "ff", count: 16) + "fb" + String(repeating: "fe", count: 15)
                   + String(repeating: "01", count: 16),
               tag: String(repeating: "00", count: 16)),
        Vector(number: 9, key: "02" + String(repeating: "00", count: 31),
               message: "fd" + String(repeating: "ff", count: 15), tag: "fa" + String(repeating: "ff", count: 15)),
        Vector(number: 10, key: "0100000000000000" + "0400000000000000" + String(repeating: "00", count: 16),
               message: "e33594d7505e43b90000000000000000" + "3394d7505e4379cd0100000000000000"
                   + String(repeating: "00", count: 16) + "01" + String(repeating: "00", count: 15),
               tag: "14000000000000005500000000000000"),
        Vector(number: 11, key: "0100000000000000" + "0400000000000000" + String(repeating: "00", count: 16),
               message: "e33594d7505e43b90000000000000000" + "3394d7505e4379cd0100000000000000"
                   + String(repeating: "00", count: 16),
               tag: "13000000000000000000000000000000"),
    ]

    @Test(arguments: vectors)
    func appendixAThree(vector: Vector) {
        #expect(tag(bytes(vector.message), key: bytes(vector.key)) == bytes(vector.tag))
    }

    /// RFC 8439 ChaCha20-Poly1305 computes its tag as Poly1305 over
    /// `pad16(aad) || pad16(ciphertext) || le64(len(aad)) || le64(len(ciphertext))`
    /// with the first 32 bytes of ChaCha20 block 0 as the one-time key
    /// (section 2.8). Rebuilding that tag from this Poly1305 and comparing it
    /// with the system's ChaChaPoly checks the MAC on many lengths, and checks
    /// the keystream source the OpenSSH cipher uses.
    @Test func matchesTheSystemChaChaPolyTag() throws {
        var generator = SystemRandomNumberGenerator()
        for length in [0, 1, 15, 16, 17, 63, 64, 65, 200, 1023] {
            let key = SymmetricKey(size: .bits256)
            let nonceBytes = (0..<12).map { _ in UInt8.random(in: 0...255, using: &generator) }
            let plaintext = (0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) }
            let aad = (0..<(length % 23)).map { _ in UInt8.random(in: 0...255, using: &generator) }
            let sealed = try ChaChaPoly.seal(
                plaintext, using: key, nonce: try ChaChaPoly.Nonce(data: nonceBytes), authenticating: aad)

            let oneTimeKey = try Insecure.ChaCha20CTR.encrypt(
                [UInt8](repeating: 0, count: 32), using: key,
                counter: try .init(offset: 0), nonce: try .init(data: nonceBytes))
            func padded(_ bytes: [UInt8]) -> [UInt8] {
                bytes + [UInt8](repeating: 0, count: (16 - bytes.count % 16) % 16)
            }
            func le64(_ value: Int) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: UInt64(value) >> (8 * $0)) } }
            let ciphertext = [UInt8](sealed.ciphertext)
            let macData = padded(aad) + padded(ciphertext) + le64(aad.count) + le64(ciphertext.count)
            #expect(tag(macData, key: [UInt8](oneTimeKey)) == [UInt8](sealed.tag), "length \(length)")
        }
    }
}
