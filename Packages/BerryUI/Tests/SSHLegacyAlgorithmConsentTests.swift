import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryUI

@Suite("Outdated SSH algorithm consent")
struct SSHLegacyAlgorithmConsentTests {
    @Test func theRefusalBecomesAQuestionAboutThatServer() throws {
        let request = try #require(WorkspaceViewModel.LegacyAlgorithmRequest(
            error: DriverError.sshLegacyAlgorithmsRequired(
                host: "old.example", port: 2222, algorithms: ["diffie-hellman-group14-sha1"])))
        #expect(request.host == "old.example" && request.port == 2222)
        #expect(request.algorithms == ["diffie-hellman-group14-sha1"])
        #expect(WorkspaceViewModel.LegacyAlgorithmRequest(error: DriverError.connectionFailed("SSH: refused")) == nil)
    }

    /// One plain sentence says what allowing does, then the server and the
    /// algorithm.
    @Test func theQuestionSaysItWeakensOnlyThatServer() {
        let request = WorkspaceViewModel.LegacyAlgorithmRequest(
            host: "old.example", port: 2222, algorithms: ["ssh-rsa"])
        let message = request.message
        #expect(message.hasPrefix(L(
            "This server only offers an outdated algorithm, and allowing it weakens the connection to this server only.")))
        #expect(message.contains("old.example:2222"))
        #expect(message.contains("ssh-rsa"))
        // A right-to-left override would make another server of it.
        let hidden = WorkspaceViewModel.LegacyAlgorithmRequest(
            host: "old\u{202E}.example", port: 22, algorithms: ["ssh-rsa"])
        #expect(hidden.message.contains("old\\u{202E}.example:22"))
    }

    /// SHA-1 sign-in is asked about in its own words: the server accepts
    /// only SHA-1 RSA signatures, rather than offers an outdated algorithm.
    @Test func theSHA1SignInQuestionSaysTheServerAcceptsOnlySHA1Signatures() {
        let request = WorkspaceViewModel.LegacyAlgorithmRequest(
            host: "old.example", port: 2222, algorithms: [DriverError.sshSHA1SignInAlgorithm])
        #expect(request.title == L("Allow SHA-1 RSA Sign-In?"))
        #expect(request.message.hasPrefix(L(
            "This server accepts only SHA-1 RSA signatures (ssh-rsa), which are outdated, and allowing them weakens the sign-in to this server only.")))
        #expect(request.message.contains("old.example:2222"))

        let other = WorkspaceViewModel.LegacyAlgorithmRequest(host: "old.example", port: 2222, algorithms: ["ssh-rsa"])
        #expect(other.title == L("Allow an Outdated Algorithm?"))
    }

    /// The servers of the profile with an algorithm allowed, in the order
    /// the tunnel reaches them, each once.
    @Test func theConnectionSheetListsTheServersWithAnAllowedAlgorithm() {
        let allowed: [String: [String]] = [
            "edge.example:2200": ["diffie-hellman-group1-sha1"], "old.example:22": ["ssh-rsa", "aes128-cbc"],
        ]
        let jumps = [
            SSHJumpHostProfile(host: "edge.example", port: 2200, username: "hop"),
            SSHJumpHostProfile(host: "plain.example", username: "hop"),
            SSHJumpHostProfile(host: "edge.example", port: 2200, username: "again"),
        ]
        let grants = SSHLegacyAlgorithmGrant.grants(sshHost: "old.example", sshPort: "", jumpHosts: jumps) {
            allowed["\($0):\($1)"] ?? []
        }
        #expect(grants == [
            SSHLegacyAlgorithmGrant(host: "edge.example", port: 2200, algorithms: ["diffie-hellman-group1-sha1"]),
            SSHLegacyAlgorithmGrant(host: "old.example", port: 22, algorithms: ["ssh-rsa", "aes128-cbc"]),
        ])
        #expect(SSHLegacyAlgorithmGrant.grants(sshHost: "", sshPort: "22", jumpHosts: []) { _, _ in ["ssh-rsa"] }
            .isEmpty)
        #expect(SSHLegacyAlgorithmGrant.grants(sshHost: "old.example", sshPort: "2222", jumpHosts: []) {
            $1 == 2222 ? ["ssh-rsa"] : []
        }.map(\.port) == [2222])
    }

    @Test func theStringsHaveAVietnameseEntry() throws {
        let path = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        for key in [
            "Allow an Outdated Algorithm?", "Allow & Reconnect", "Algorithm:",
            "This server only offers an outdated algorithm, and allowing it weakens the connection to this server only.",
            "Outdated Algorithms", "Revoke", "Revoke the outdated algorithms allowed for %@",
            "These servers only offer outdated algorithms. Revoking stops their use; the next connection asks again.",
            "Allow SHA-1 RSA Sign-In?",
            "This server accepts only SHA-1 RSA signatures (ssh-rsa), which are outdated, and allowing them weakens the sign-in to this server only.",
        ] {
            let missing = "\u{0}missing"
            #expect(bundle.localizedString(forKey: key, value: missing, table: nil) != missing, "no entry for \(key)")
        }
    }
}
