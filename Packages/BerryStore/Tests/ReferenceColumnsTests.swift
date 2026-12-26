import BerryDriverKit
import Foundation
import Testing

@testable import BerryStore

@Suite("Columns shown of a referenced table")
struct ReferenceColumnsTests {
    @Test func theyAreKeptForEachTableOfAConnection() throws {
        let store = try BerryStore(path: ":memory:")
        let profile = ConnectionProfile(driverID: "postgres", name: "shop")
        try store.save(profile)
        let people = TableRef(database: "crm", name: "people"), others = TableRef(database: "archive", name: "people")
        #expect(try store.referenceColumns(profileID: profile.id, of: people) == nil)
        try store.setReferenceColumns(["name"], profileID: profile.id, of: people)
        try store.setReferenceColumns(["name", "e-mail \"x\""], profileID: profile.id, of: people)
        try store.setReferenceColumns([], profileID: profile.id, of: others)
        #expect(try store.referenceColumns(profileID: profile.id, of: people) == ["name", "e-mail \"x\""])
        #expect(try store.referenceColumns(profileID: profile.id, of: others) == [])
        try store.deleteProfile(id: profile.id)
        #expect(try store.referenceColumns(profileID: profile.id, of: people) == nil)
        #expect(throws: (any Error).self) { try store.setReferenceColumns([], profileID: profile.id, of: people) }
    }
}
