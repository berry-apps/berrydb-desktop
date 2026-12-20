import BerryTunnel
import Foundation
import Testing

@testable import BerryUI

@Suite("SSH tunnel end alert")
struct SSHTunnelEndAlertTests {
    @Test func theAlertsStringsHaveAVietnameseEntry() throws {
        let path = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        let reasons = [SSHTunnelEnd.serverStartedKeyExchange, .keepAliveUnanswered, .connectionClosed].map(\.message)
        let unsavedChanges = [
            "Unsaved Changes", "Close Anyway", "Reconnect Anyway",
            "There are %lld tab(s) with unsaved changes. Are you sure you want to close them?",
            "There are %lld tab(s) with unsaved changes. Reconnecting closes them and discards the changes.",
        ]
        for key in ["SSH Connection Ended", "Reconnect"] + reasons + unsavedChanges {
            let missing = "\u{0}missing"
            #expect(bundle.localizedString(forKey: key, value: missing, table: nil) != missing, "no entry for \(key)")
        }
    }

    /// The alert shows the tunnel's reason in the app's language, each
    /// reason its own sentence.
    @Test func eachReasonReadsAsItsOwnLocalizedSentence() {
        let reasons: [SSHTunnelEnd] = [.serverStartedKeyExchange, .keepAliveUnanswered, .connectionClosed]
        let messages = reasons.map(WorkspaceViewModel.TunnelEnd.message(for:))
        #expect(Set(messages).count == reasons.count)
        #expect(messages[0] == L(
            "The SSH server started a new key exchange, which this connection does not support yet; reconnect to continue."))
    }
}
