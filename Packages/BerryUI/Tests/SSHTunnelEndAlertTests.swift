import Foundation
import Testing

@testable import BerryUI

@Suite("SSH tunnel end alert")
struct SSHTunnelEndAlertTests {
    @Test func theAlertsStringsHaveAVietnameseEntry() throws {
        let path = try #require(berryModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        for key in ["SSH Connection Ended", "Reconnect"] {
            let missing = "\u{0}missing"
            #expect(bundle.localizedString(forKey: key, value: missing, table: nil) != missing, "no entry for \(key)")
        }
    }
}
