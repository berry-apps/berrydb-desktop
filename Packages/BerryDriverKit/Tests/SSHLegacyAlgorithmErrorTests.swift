import Foundation
import Testing

@testable import BerryDriverKit

@Suite("Outdated SSH algorithm error")
struct SSHLegacyAlgorithmErrorTests {
    @Test func theMessageNamesTheServerAndTheAlgorithm() {
        let text = DriverError.sshLegacyAlgorithmsRequired(
            host: "old.example", port: 2222, algorithms: ["diffie-hellman-group14-sha1"]
        ).localizedDescription
        // The port is written as typed, without digit grouping.
        #expect(text.contains("old.example:2222"))
        #expect(text.contains("diffie-hellman-group14-sha1"))
    }

    /// SHA-1 sign-in is not an algorithm the server offers but the only
    /// RSA signature it accepts, so its refusal says so in its own words.
    @Test func theSHA1SignInMessageSaysTheServerAcceptsOnlySHA1Signatures() {
        #expect(DriverError.sshSHA1SignInAlgorithm == "ssh-rsa sign-in")
        let text = DriverError.sshLegacyAlgorithmsRequired(
            host: "old.example", port: 2222, algorithms: [DriverError.sshSHA1SignInAlgorithm]
        ).localizedDescription
        #expect(text.contains("old.example:2222"))
        #expect(text.contains("accepts only SHA-1 RSA signatures (ssh-rsa)"), "\(text)")
        #expect(!text.contains("only offers an outdated algorithm"))
    }

    @Test(arguments: [
        ("The SSH server %@:%@ only offers an outdated algorithm (%@), which is used only after you allow it for this server.", 3),
        ("The SSH server %@:%@ accepts only SHA-1 RSA signatures (ssh-rsa), which are outdated, so an RSA key signs in to it only after you allow them for this server.", 2),
    ])
    func everyShippedLanguageHasTheMessage(key: String, arguments: Int) throws {
        let resources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources")
        for language in ["en", "vi"] {
            let bundle = try #require(Bundle(path: resources.appendingPathComponent("\(language).lproj").path))
            let missing = "\u{0}missing"
            let value = bundle.localizedString(forKey: key, value: missing, table: nil)
            #expect(value != missing, "\(language).lproj has no entry")
            for index in 1...arguments { #expect(value.contains("%\(index)$@")) }
        }
    }
}
