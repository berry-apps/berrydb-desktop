import BerryDriverKit
import Foundation
import Testing

@testable import BerryDriverMongo

/// Verified against RFC 7677's own worked example, fetched and grepped
/// directly from https://www.rfc-editor.org/rfc/rfc7677.txt (not transcribed
/// from memory) — username 'user', password 'pencil'. Same "verify against a
/// real, independently-fetched vector" discipline `SigV4SignerTests` used for
/// AWS SigV4.
@Suite("SCRAM, against published conversations")
struct SCRAMTests {
    // The server appends its own random suffix to the client nonce to form
 // the combined nonce — RFC 7677's example combined nonce is:
    //   rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0
    private let clientNonce = "rOprNGfwEbeRWgbNEkqO"
    private let combinedNonce = "rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0"
    private let serverFirstMessage =
        "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096"
    private let expectedClientFinalMessage =
        "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,"
            + "p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ="
    private let serverFinalMessage = "v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4="

    @Test func clientFirstMessageMatchesRFC() {
        let first = SCRAM.clientFirst(username: "user", nonce: clientNonce)
        #expect(first.message == "n,,n=user,r=rOprNGfwEbeRWgbNEkqO")
        #expect(first.messageBare == "n=user,r=rOprNGfwEbeRWgbNEkqO")
    }

    @Test func serverFirstMessageParsesToRFCFields() throws {
        let parsed = try SCRAM.parseServerFirst(serverFirstMessage)
        #expect(parsed.nonce == combinedNonce)
        #expect(parsed.salt.base64EncodedString() == "W22ZaJ0SNY7soEsUEjb6gQ==")
        #expect(parsed.iterations == 4096)
    }

    @Test func clientFinalMessageAndServerSignatureMatchRFC() throws {
        let clientFirst = SCRAM.clientFirst(username: "user", nonce: clientNonce)
        let serverFirst = try SCRAM.parseServerFirst(serverFirstMessage)
        let clientFinal = try SCRAM.clientFinal(password: "pencil", clientFirst: clientFirst, serverFirst: serverFirst, mechanism: .scramSHA256)

        #expect(clientFinal.message == expectedClientFinalMessage)
        #expect(clientFinal.serverSignatureExpected.base64EncodedString() == "6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=")

        // The full conversation: verifying the RFC's own server-final message
        // against what we independently computed must succeed.
        try SCRAM.verifyServerFinal(serverFinalMessage, expected: clientFinal.serverSignatureExpected)
    }

    @Test func verifyServerFinalRejectsATamperedSignature() throws {
        let clientFirst = SCRAM.clientFirst(username: "user", nonce: clientNonce)
        let serverFirst = try SCRAM.parseServerFirst(serverFirstMessage)
        let clientFinal = try SCRAM.clientFinal(password: "pencil", clientFirst: clientFirst, serverFirst: serverFirst, mechanism: .scramSHA256)

        #expect(throws: SCRAM.SCRAMError.self) {
            try SCRAM.verifyServerFinal("v=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", expected: clientFinal.serverSignatureExpected)
        }
    }

    @Test func clientFinalRejectsANonceThatDoesNotExtendTheClientNonce() throws {
        let clientFirst = SCRAM.clientFirst(username: "user", nonce: clientNonce)
        let tamperedServerFirst = try SCRAM.parseServerFirst("r=totally-different-nonce,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096")
        #expect(throws: SCRAM.SCRAMError.self) {
            _ = try SCRAM.clientFinal(password: "pencil", clientFirst: clientFirst, serverFirst: tamperedServerFirst, mechanism: .scramSHA256)
        }
    }

    @Test func generateNonceProducesDistinctBase64Values() {
        let a = SCRAM.generateNonce()
        let b = SCRAM.generateNonce()
        #expect(a != b)
        #expect(Data(base64Encoded: a) != nil)
    }

    /// The specification sets 4096 as the least a client may accept, so a
    /// server in the middle cannot ask for a proof that is cheap to attack:
    /// https://github.com/mongodb/specifications/blob/master/source/auth/auth.md#scram-sha-256.
    @Test(arguments: [-1, 0, 1, 4095])
    func anIterationCountBelowTheMinimumIsRefused(iterations: Int) {
        #expect(throws: SCRAM.SCRAMError.self) {
            try SCRAM.parseServerFirst("r=nonce,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=\(iterations)")
        }
    }

    @Test(arguments: [SCRAMKeys.maximumIterations + 1, Int(Int32.max), .max])
    func anIterationCountAboveTheMaximumIsRefused(iterations: Int) {
        let error = #expect(throws: DriverError.self) {
            try SCRAM.parseServerFirst("r=nonce,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=\(iterations)")
        }
        #expect(error?.errorDescription?.contains(SCRAMKeys.maximumIterations.formatted()) == true)
    }

    @Test func theMaximumIterationCountIsAccepted() throws {
        let message = "r=nonce,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=\(SCRAMKeys.maximumIterations)"
        #expect(try SCRAM.parseServerFirst(message).iterations == SCRAMKeys.maximumIterations)
    }

    /// Of a task that is cancelled already, so that no clock decides.
    @Test func aCancelledTaskEndsTheCalculation() async {
        let clientFirst = SCRAM.clientFirst(username: "user", nonce: clientNonce)
        let message = serverFirstMessage
        await #expect(throws: CancellationError.self) {
            try await Task {
                withUnsafeCurrentTask { $0?.cancel() }
                _ = try SCRAM.clientFinal(
                    password: "pencil", clientFirst: clientFirst, serverFirst: SCRAM.parseServerFirst(message),
                    mechanism: .scramSHA256
                )
            }.value
        }
    }

    @Test func theMinimumIterationCountIsAccepted() throws {
        #expect(try SCRAM.parseServerFirst("r=nonce,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096").iterations == 4096)
    }

    /// The conversation of RFC 5802 section 5
    /// (https://www.rfc-editor.org/rfc/rfc5802#section-5), user "user" and
    /// password "pencil". It keys PBKDF2 with the password itself, where
    /// MongoDB uses a digest of it, so it checks the hash without the digest.
    @Test func scramSha1MatchesTheRFC5802Conversation() throws {
        let clientFirst = SCRAM.clientFirst(username: "user", nonce: "fyko+d2lbbFgONRv9qkxdawL")
        #expect(clientFirst.message == "n,,n=user,r=fyko+d2lbbFgONRv9qkxdawL")
        let serverFirst = try SCRAM.parseServerFirst(
            "r=fyko+d2lbbFgONRv9qkxdawL3rfcNHYJY1ZVvWVs7j,s=QSXCR+Q6sek8bf92,i=4096"
        )
        let clientFinal = try SCRAM.clientFinal(
            password: "pencil", clientFirst: clientFirst, serverFirst: serverFirst, mechanism: .scramSHA1
        )
        #expect(clientFinal.message == "c=biws,r=fyko+d2lbbFgONRv9qkxdawL3rfcNHYJY1ZVvWVs7j,p=v0X8v3Bz2T0CJGbJQyF0X+HI4Ts=")
        try SCRAM.verifyServerFinal("v=rmF9pqV8S7suAoZWja4dJRkFsKQ=", expected: clientFinal.serverSignatureExpected)
    }

    /// U+2163 is "IV" after SASLprep. SCRAM-SHA-256 prepares it so, and
    /// SCRAM-SHA-1 hashes the bytes typed.
    @Test func onlyScramSha256PreparesThePassword() throws {
        #expect(try SCRAM.preparedPassword("\u{2163}", username: "u", mechanism: .scramSHA256) == "IV")
        let raw = try SCRAM.preparedPassword("\u{2163}", username: "u", mechanism: .scramSHA1)
        let prepared = try SCRAM.preparedPassword("IV", username: "u", mechanism: .scramSHA1)
        #expect(raw != prepared)
    }
}
