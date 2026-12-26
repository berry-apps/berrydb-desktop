import Foundation
import Testing

@testable import BerryDriverKit

@Suite("Statements held back")
struct NotSentTests {
    /// The person can read it when the connection is back already.
    @Test func whatALostConnectionHeldBackIsTrueAfterItsReturn() throws {
        let english = DriverError.notSent(.connectionDown).localizedDescription
        #expect(english == "This was not sent, because the SSH connection dropped. Run it again once the connection is back.")
        let path = try #require(driverKitModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        let vietnamese = bundle.localizedString(forKey: english, value: "?", table: nil)
        #expect(vietnamese == "Chưa gửi đi vì kết nối SSH đã bị ngắt. Hãy chạy lại khi có kết nối.")
    }
}
