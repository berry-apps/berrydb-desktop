import Foundation
import Testing

@testable import BerryDriverKit

/// The wording of a client certificate or key that cannot be used.
@Suite("Client identity file errors")
struct ClientIdentityFileTests {
    private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

    @Test("A missing file names the file and the system's reason")
    func missingFile() {
        let path = NSTemporaryDirectory() + "berry_missing_\(UUID().uuidString).pem"
        do {
            _ = try ClientIdentityFile.read(path, role: .certificate)
            Issue.record("reading a missing file should throw")
        } catch DriverError.connectionFailed(let detail) {
            #expect(detail.hasPrefix("Could not read the client certificate file \(path): "))
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test("A file without a PEM certificate says so")
    func noCertificate() {
        let reason = ClientIdentityFile.reason(role: .certificate, pem: bytes("junk"), error: nil)
        #expect(reason == "it holds no PEM certificate")
    }

    @Test("A PEM certificate that does not parse is called malformed")
    func malformedCertificate() {
        let pem = "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n"
        let reason = ClientIdentityFile.reason(role: .certificate, pem: bytes(pem), error: nil)
        #expect(reason.hasPrefix("its PEM certificate is malformed"))
    }

    @Test("A file without a PEM key says so")
    func noKey() {
        let reason = ClientIdentityFile.reason(role: .key, pem: bytes("junk"), error: nil)
        #expect(reason == "it holds no PEM private key")
    }

    @Test("A PEM key that does not parse is called malformed")
    func malformedKey() {
        let pem = "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n"
        let reason = ClientIdentityFile.reason(role: .key, pem: bytes(pem), error: nil)
        #expect(reason.hasPrefix("its PEM private key is malformed"))
    }

    @Test("Both encrypted key forms are reported as passphrase-protected", arguments: [
        "-----BEGIN ENCRYPTED PRIVATE KEY-----\nAAAA\n-----END ENCRYPTED PRIVATE KEY-----\n",
        "-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-256-CBC,00\n\nAAAA\n-----END RSA PRIVATE KEY-----\n",
    ])
    func encryptedKey(pem: String) {
        let reason = ClientIdentityFile.reason(role: .key, pem: bytes(pem), error: nil)
        #expect(reason.contains("passphrase"))
    }
}
