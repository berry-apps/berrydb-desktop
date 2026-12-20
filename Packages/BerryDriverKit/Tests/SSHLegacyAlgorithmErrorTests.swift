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

    @Test func everyShippedLanguageHasTheMessage() throws {
        let resources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources")
        let key = "The SSH server %@:%@ only offers an outdated algorithm (%@), which is used only after you allow it for this server."
        for language in ["en", "vi"] {
            let bundle = try #require(Bundle(path: resources.appendingPathComponent("\(language).lproj").path))
            let missing = "\u{0}missing"
            let value = bundle.localizedString(forKey: key, value: missing, table: nil)
            #expect(value != missing, "\(language).lproj has no entry")
            #expect(value.contains("%1$@") && value.contains("%2$@") && value.contains("%3$@"))
        }
    }
}
