import Foundation
import Testing

@testable import BerryAppGroup

@Suite("App group")
struct AppGroupTests {
    /// The test runner is not signed with the application-groups
    /// entitlement, although macOS would still hand it a container URL for
    /// the group.
    @Test func unentitledProcessHasNoContainer() {
        #expect(AppGroup.containerURL() == nil)
    }
}
