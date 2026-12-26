import Foundation
import Testing

@testable import BerryStore

@Suite("Saved schema comparisons")
struct SavedSchemaComparisonTests {
    @Test func aComparisonIsKeptUntilOneOfItsConnectionsIsDeleted() throws {
        let store = try BerryStore(path: ":memory:")
        let profiles = ["a", "b", "c"].map { ConnectionProfile(driverID: "sqlite", name: $0) }
        for profile in profiles { try store.save(profile) }
        let day = Date(timeIntervalSince1970: 1_797_000_000)
        var first = SavedSchemaComparison(
            name: "dev", sourceProfileID: profiles[0].id, targetProfileID: profiles[1].id, settingsJSON: "{}", updatedAt: day
        )
        let second = SavedSchemaComparison(
            name: "Archive", sourceProfileID: profiles[2].id, targetProfileID: profiles[0].id, settingsJSON: "{}", updatedAt: day
        )
        try store.save(first)
        try store.save(second)
        #expect(try store.savedSchemaComparisons() == [second, first])

        first.settingsJSON = "{\"ignored\":[]}"
        try store.save(first)
        #expect(try store.savedSchemaComparisons() == [second, first])

        try store.deleteProfile(id: profiles[1].id)
        #expect(try store.savedSchemaComparisons() == [second])
        try store.deleteSchemaComparison(id: second.id)
        #expect(try store.savedSchemaComparisons().isEmpty)
    }
}
