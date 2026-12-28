import Foundation
import GRDB
import Testing

@testable import BerryStore

@Suite("Stored named points of a schema")
struct SchemaPointStoreTests {
    private let profile = UUID()

    private func day(_ number: Double) -> Date { Date(timeIntervalSince1970: number * 86_400) }

    private func makeStore() throws -> BerryStore {
        let store = try BerryStore(path: ":memory:")
        try store.save(ConnectionProfile(id: profile, driverID: "postgres", name: "Shop"))
        return store
    }

    private func add(
        _ name: String, at date: Date, copy: String = "schema", to id: UUID? = nil, limit: Int = 10_000, in store: BerryStore
    ) throws -> SchemaPointRecord {
        try store.addSchemaPoint(
            profileID: id ?? profile, name: name, note: "", takenAt: date, coverageJSON: "{}", copy: copy, limit: limit
        )
    }

    /// A text that compression hardly makes shorter.
    private func noise(_ count: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return String((0..<count).map { _ in Character(UnicodeScalar(UInt8.random(in: 33...126, using: &generator))) })
    }

    @Test func pointsAreListedLatestFirstAndCanBeRenamedAndDeleted() throws {
        let store = try makeStore()
        let old = try add("Before the move", at: day(1), copy: "old", in: store)
        let new = try add("Release 2", at: day(3), copy: "new", in: store)
        #expect(try store.schemaPoints(profileID: profile) == [new, old])
        #expect(try store.schemaPointCopy(id: old.id) == "old")
        #expect(old.storedBytes > 0)

        #expect(try store.updateSchemaPoint(id: old.id, name: "Before", note: "The old server"))
        let changed = try #require(try store.schemaPoints(profileID: profile).last)
        #expect(changed.name == "Before" && changed.note == "The old server" && changed.takenAt == day(1))
        #expect(try store.schemaPointCopy(id: old.id) == "old")

        try store.deleteSchemaPoint(id: old.id)
        #expect(try store.schemaPoints(profileID: profile) == [new])
        #expect(try store.schemaPointCopy(id: old.id) == nil)
        #expect(try !store.updateSchemaPoint(id: old.id, name: "a", note: ""))
    }

    @Test func aPointThatDoesNotFitIsNotStored() throws {
        let store = try makeStore(), other = UUID()
        try store.save(ConnectionProfile(id: other, driverID: "postgres", name: "Blog"))
        let first = try add("a", at: day(1), copy: noise(4_000), in: store)
        let limit = first.storedBytes + 100
        let thrown = #expect(throws: SchemaPointsFull.self) { try add("b", at: day(2), copy: noise(4_000), limit: limit, in: store) }
        #expect(thrown?.used == first.storedBytes && thrown?.limit == limit)
        #expect((thrown?.needed ?? 0) > 100)
        #expect(try store.schemaPoints(profileID: profile) == [first])
        // Each connection has its own room, and a deleted point gives it back.
        _ = try add("c", at: day(2), copy: noise(3_000), to: other, limit: limit, in: store)
        try store.deleteSchemaPoint(id: first.id)
        _ = try add("d", at: day(3), copy: noise(3_000), limit: limit, in: store)
        #expect(try store.schemaPoints(profileID: profile).map(\.name) == ["d"])
    }

    @Test func cleaningUpTheHistoryLeavesThePoints() throws {
        let store = try makeStore()
        let object = SchemaListedObject(database: "shop", name: "orders", kind: "table", fingerprint: "v1")
        _ = try store.applySchemaListing(profileID: profile, objects: [object], relations: [], now: day(1))
        let point = try add("a", at: day(1), in: store)
        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["blog"], now: day(2))
        try store.pruneSchemaHistory(profileID: profile, olderThan: day(400), keepingAtMost: 0)
        #expect(try store.schemaPoints(profileID: profile) == [point])
        try store.deleteSchemaGraph(profileID: profile)
        #expect(try store.schemaPoints(profileID: profile) == [point])
        #expect(try store.schemaPointCopy(id: point.id) == "schema")
    }

    @Test func thePointsGoWithTheirConnectionAlone() throws {
        let store = try makeStore(), other = UUID()
        try store.save(ConnectionProfile(id: other, driverID: "postgres", name: "Shop"))
        _ = try add("a", at: day(1), in: store)
        let kept = try add("a", at: day(1), to: other, in: store)
        try store.save(ConnectionProfile(id: other, driverID: "postgres", name: "Renamed"))
        #expect(try store.contents(ofConnection: profile).schemaPoints == 1)

        try store.deleteProfile(id: profile)
        #expect(try store.schemaPoints(profileID: profile).isEmpty)
        #expect(try store.schemaPoints(profileID: other) == [kept])
        // One that is not saved has none.
        #expect(throws: (any Error).self) { try add("b", at: day(2), in: store) }
    }

    @Test func anOlderStoreKeepsWhatItHas() throws {
        let queue = try DatabaseQueue(configuration: BerryStoreMigrationRecoveryTests.configuration)
        try BerryStore.migrator.migrate(queue, upTo: "v247-connection-names")
        try queue.write { db in
            try db.execute(
                sql: "INSERT INTO connection_profile (id, driverID, name, sortOrder, createdAt, tlsMode, sshEnabled, historyEnabled, elasticsearchAPIKeyEnabled) VALUES (?, 'postgres', 'Shop', 0, ?, 'prefer', 0, 1, 0)",
                arguments: [profile, day(0)]
            )
            try db.execute(sql: """
                INSERT INTO schema_object (profileID, database, name, kind, searchName, firstSeen) VALUES (?, 'shop', 'a', 'table', 'a', ?)
                """, arguments: [profile, day(1)])
        }
        func schema() throws -> [String: String] {
            try queue.read { db in
                let rows = try Row.fetchAll(db, sql: "SELECT name, sql FROM sqlite_master WHERE sql IS NOT NULL")
                return Dictionary(rows.map { ($0["name"] as String, $0["sql"] as String) }, uniquingKeysWith: { first, _ in first })
            }
        }
        let before = try schema()
        try BerryStore.migrator.migrate(queue, upTo: "v248-schema-points")
        let after = try schema()
        #expect(before.allSatisfy { after[$0.key] == $0.value })
        #expect(Set(after.keys).subtracting(before.keys).allSatisfy { $0.contains("schema_point") })

        try BerryStore.migrator.migrate(queue)
        let store = BerryStore(dbQueue: queue)
        #expect(try store.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM schema_object") } == 1)
        let point = try add("a", at: day(2), in: store)
        #expect(try store.schemaPoints(profileID: profile) == [point])
    }
}
