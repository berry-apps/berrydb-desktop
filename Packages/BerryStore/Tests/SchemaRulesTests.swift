import Foundation
import GRDB
import Testing

@testable import BerryStore

@Suite("Stored rules of tables")
struct SchemaRulesTests {
    private let profile = UUID()
    private let now = Date(timeIntervalSince1970: 1_000)

    private func table(_ name: String, in database: String? = "shop") -> SchemaListedObject {
        SchemaListedObject(database: database, name: name, kind: "table", fingerprint: "f")
    }

    private func rules(_ name: String, _ text: String, in database: String? = "shop") -> SchemaRulesRecord {
        SchemaRulesRecord(database: database, name: name, kind: "table", rules: text)
    }

    private func list(_ objects: [SchemaListedObject], in store: BerryStore) throws {
        _ = try store.applySchemaListing(profileID: profile, objects: objects, relations: [], now: now)
    }

    private func names(_ store: BerryStore) throws -> [String] {
        try store.schemaRules(profileID: profile).map(\.name).sorted()
    }

    private func write(_ hash: String, _ name: String, in store: BerryStore) throws {
        let detail = SchemaDetailWrite(
            database: "shop", name: name, kind: "table", fingerprint: hash, definitionHash: hash, definition: hash,
            columnText: "", indexText: ""
        )
        _ = try store.applySchemaDetails(profileID: profile, details: [detail], now: now, changeID: nil)
    }

    @Test func rulesOfCurrentObjectsAreKeptAndTheOthersNamedFirst() throws {
        let store = try BerryStore(path: ":memory:")
        try list([table("a"), table("b"), table("c", in: nil)], in: store)
        #expect(try store.applySchemaRules(
            profileID: profile, rules: [rules("a", "{1}"), rules("gone", "{}"), rules("c", "{3}", in: nil)], scope: nil
        ))
        #expect(try store.schemaRules(profileID: profile, names: ["c", "x"]) == [rules("c", "{3}", in: nil)])
        #expect(try names(store) == ["a", "c"])
        #expect(try store.schemaObjectsByRules(profileID: profile).map(\.object.name) == ["b", "c", "a"])
        // The same text again writes nothing.
        #expect(try !store.applySchemaRules(profileID: profile, rules: [rules("a", "{1}")], scope: nil))
        #expect(try store.applySchemaRules(profileID: profile, rules: [rules("a", "{2}")], scope: nil))
        // Rules are no version of the schema.
        #expect(try store.schemaChangeMarks(profileID: profile).count == 1)
    }

    @Test func rulesGoWithWhatTheyDescribe() throws {
        let store = try BerryStore(path: ":memory:")
        try list(["a", "b", "c"].map { table($0) } + [table("d", in: "other")], in: store)
        for name in ["a", "b", "c"] { try write("1", name, in: store) }
        try store.applySchemaRules(
            profileID: profile, rules: ["a", "b", "c"].map { rules($0, "{}") } + [rules("d", "{}", in: "other")], scope: nil
        )
        // A new version, a table that is gone, a schema left out of the scope.
        try write("2", "a", in: store)
        #expect(try names(store) == ["b", "c", "d"])
        try list(["a", "c"].map { table($0) } + [table("d", in: "other")], in: store)
        #expect(try names(store) == ["c", "d"])
        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["shop"], now: now)
        #expect(try names(store) == ["c"])
        #expect(throws: ScopeChanged.self) {
            try store.applySchemaRules(profileID: profile, rules: [rules("c", "{4}")], scope: PassScope(selectedSchemas: nil))
        }
        try store.deleteSchemaGraph(profileID: profile)
        #expect(try names(store).isEmpty)
    }

    /// `v42` is the last migration of version 1.2.2.
    @Test func aSchemaStoredBeforeOpensWithoutRules() throws {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try SQLiteVecExtension.install(into: db) }
        let queue = try DatabaseQueue(configuration: configuration)
        try BerryStore.migrator.migrate(queue, upTo: "v42-query-replay-plan-kind")
        try queue.write { db in
            try db.execute(
                sql: "INSERT INTO schema_object (profileID, database, name, kind, firstSeen, searchName) VALUES (?, 'shop', 'a', 'table', ?, 'a')",
                arguments: [profile, now]
            )
        }
        try BerryStore.migrator.migrate(queue)
        let rows = try queue.read { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM schema_object"), try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM schema_object_rules"))
        }
        #expect(rows.0 == 1 && rows.1 == 0)
    }
}
