import Foundation
import GRDB
import Testing

@testable import BerryStore

@Suite("Stored schema baseline")
struct SchemaBaselineStoreTests {
    private let profile = UUID()

    private func day(_ number: Double) -> Date { Date(timeIntervalSince1970: number * 86_400) }

    private func makeStore() throws -> BerryStore {
        let store = try BerryStore(path: ":memory:")
        try store.save(ConnectionProfile(id: profile, driverID: "postgres", name: "Shop"))
        return store
    }

    private func pin(at date: Date, _ copy: String = "schema", in store: BerryStore) throws -> SchemaBaselineRecord {
        let baseline = SchemaBaselineRecord(
            profileID: profile, sourceJSON: "{}", takenAt: day(1), pinnedAt: date, settingsJSON: "[]", acceptedJSON: "[]"
        )
        try store.pinSchemaBaseline(baseline, copy: copy)
        return baseline
    }

    @Test("Cases 5, 6 and 10: one time of drift lasts at most, and it ends with its reason")
    func aDriftBeginsAndEndsOnce() throws {
        let store = try makeStore()
        let first = try pin(at: day(1), in: store)
        try store.updateSchemaBaseline(profileID: profile, id: first.id) { _ in .ends(at: day(1.5), .matched) }
        #expect(try store.schemaDrifts(profileID: profile, limit: 9).isEmpty)
        for number in [2.0, 3] {
            try store.updateSchemaBaseline(profileID: profile, id: first.id) { record in
                record.checkJSON = "\(number)"
                return .begins(at: day(number))
            }
        }
        let open = try store.schemaDrifts(profileID: profile, limit: 9)
        #expect(open.map(\.beganAt) == [day(2)] && open.map(\.endedAt) == [nil] && open.map(\.baselineAt) == [day(1)])
        #expect(try store.schemaBaseline(profileID: profile)?.checkJSON == "3.0")
        try store.updateSchemaBaseline(profileID: profile, id: first.id) { _ in .ends(at: day(4), .matched) }
        // A schema that was read before the end does not go back behind it.
        try store.updateSchemaBaseline(profileID: profile, id: first.id) { _ in .begins(at: day(3)) }
        #expect(try store.schemaDrifts(profileID: profile, limit: 9).map(\.beganAt) == [day(4), day(2)])

        let second = try pin(at: day(6), "another", in: store)
        let drifts = try store.schemaDrifts(profileID: profile, limit: 9)
        #expect(drifts.map(\.reason) == [.renewed, .matched] && drifts.map(\.endedAt) == [day(6), day(4)])
        // What a check of the one before found is not written to this one.
        #expect(try store.updateSchemaBaseline(profileID: profile, id: first.id) { _ in .begins(at: day(7)) } == nil)
        #expect(try store.schemaDrifts(profileID: profile, limit: 9).count == 2)
        #expect(try store.schemaBaselineCopy(profileID: profile, id: first.id) == nil)
        #expect(try store.schemaBaselineCopy(profileID: profile, id: second.id) == "another")
        #expect(try store.schemaBaseline(profileID: profile)?.checkJSON == nil)
    }

    @Test("Cases 15 and 16: the copy goes with the baseline, and all of it with the connection")
    func theCopyIsDeleted() throws {
        let store = try makeStore()
        func rows(_ table: String) throws -> Int? { try store.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(table)") } }
        let baseline = try pin(at: day(1), in: store)
        try store.updateSchemaBaseline(profileID: profile, id: baseline.id) { _ in .begins(at: day(2)) }
        try store.deleteSchemaBaseline(profileID: profile, at: day(3))
        #expect(try rows("schema_baseline") == 0)
        #expect(try store.schemaDrifts(profileID: profile, limit: 9).map(\.reason) == [.removed])

        _ = try pin(at: day(4), in: store)
        try store.deleteProfile(id: profile)
        #expect(try rows("schema_baseline") == 0 && rows("schema_drift") == 0)
        // And one that is not saved has none.
        #expect(throws: (any Error).self) { try pin(at: day(5), in: store) }
    }

    @Test("Case 20: the schema to check is read from the current rows alone")
    func theCurrentSchemaIsReadWithoutTheHistory() throws {
        let store = try makeStore()
        #expect(try store.currentRecordedSchema(profileID: profile) == nil)
        for number in 1...4 {
            let object = SchemaListedObject(database: "shop", name: "orders", kind: "table", fingerprint: "v\(number)")
            _ = try store.applySchemaListing(profileID: profile, objects: [object], relations: [], now: day(Double(number)))
            let detail = SchemaDetailWrite(
                database: "shop", name: "orders", kind: "table", fingerprint: "v\(number)", definitionHash: "v\(number)",
                definition: "v\(number)", columnText: "", indexText: ""
            )
            _ = try store.applySchemaDetails(profileID: profile, details: [detail], now: day(Double(number)), changeID: nil)
            try store.updateSchemaGraphState(profileID: profile) { $0.lastCheckedAt = day(Double(number)) }
            let rules = SchemaRulesRecord(database: "shop", name: "orders", kind: "table", rules: "r\(number)")
            try store.applySchemaRules(
                profileID: profile, rules: [rules], scope: nil,
                history: .init(now: day(Double(number)), readAt: day(Double(number))) { _, _ in .none }
            )
        }
        let current = try #require(try store.currentRecordedSchema(profileID: profile))
        #expect(current.asOf == day(4))
        #expect(current.rows?.objects.map(\.definition) == ["v4"] && current.rows?.rules.map(\.rules) == ["r4"])
        for (sql, index) in [
            (BerryStore.currentObjectsSQL, "schema_object_current"), (BerryStore.currentRelationsSQL, "schema_relation_current"),
        ] {
            let plan = try store.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: [profile]).map { $0["detail"] as String }
            }
            #expect(plan.first?.hasPrefix("SEARCH") == true && plan.first?.contains(index) == true, "\(plan)")
        }
    }
}
