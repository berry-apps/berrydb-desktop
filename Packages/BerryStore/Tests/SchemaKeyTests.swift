import Foundation
import GRDB
import Testing

@testable import BerryStore

@Suite("Foreign keys and view sources in the schema store")
struct SchemaKeyTests {
    private let profile = UUID()
    private let t1 = Date(timeIntervalSince1970: 1_000)
    private let t2 = Date(timeIntervalSince1970: 2_000)
    private let t3 = Date(timeIntervalSince1970: 3_000)

    private func pair(
        _ column: String, _ referenced: String, of name: String?, key: String = "", position: Int = 0, to target: String = "orders"
    ) -> SchemaListedRelation {
        SchemaListedRelation(
            srcDatabase: "shop", srcName: "lines", srcColumn: column, dstDatabase: "shop", dstName: target, dstColumn: referenced,
            constraintName: name, keyID: key, position: position
        )
    }

    private let objects = ["lines", "orders", "recent"].map {
        SchemaListedObject(database: "shop", name: $0, kind: $0 == "recent" ? "view" : "table", fingerprint: "f")
    }

    /// A store as release 1.2.2 left it: the tables above, a key on two
    /// columns, an unnamed key and one that was dropped at `t2`.
    private func storeOfRelease122() throws -> DatabaseQueue {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try SQLiteVecExtension.install(into: db) }
        let queue = try DatabaseQueue(configuration: configuration)
        try BerryStore.migrator.migrate(queue, upTo: "v38-file-bookmarks")
        try queue.write { db in
            for (at, added, dropped) in [(t1, 3, 0), (t2, 0, 1)] {
                try db.execute(sql: """
                    INSERT INTO schema_change (profileID, at, added, changed, removed, relationsAdded, relationsRemoved)
                    VALUES (?, ?, ?, 0, 0, 0, ?)
                    """, arguments: [profile, at, added, dropped])
            }
            for object in objects {
                try db.execute(sql: """
                    INSERT INTO schema_object (profileID, database, name, kind, fingerprint, definitionHash, definition, searchName, firstSeen, changeID)
                    VALUES (?, 'shop', ?, ?, 'f', 'h', ?, ?, ?, 1)
                    """, arguments: [profile, object.name, object.kind, StoredDefinition(text: "{}"), object.name, t1])
            }
            let relations: [(String, String, String?, Date?)] = [
                ("tenant_id", "tenant_id", "lines_order", nil), ("order_id", "id", "lines_order", nil),
                ("parent_id", "id", nil, nil), ("old_id", "id", "lines_old", t2),
            ]
            for (column, referenced, name, removedAt) in relations {
                try db.execute(sql: """
                    INSERT INTO schema_relation (profileID, srcDatabase, srcName, srcColumn, dstDatabase, dstName, dstColumn,
                                                 constraintName, firstSeen, removedAt, changeID, removedByChangeID)
                    VALUES (?, 'shop', 'lines', ?, 'shop', 'orders', ?, ?, ?, ?, 1, ?)
                    """, arguments: [profile, column, referenced, name, t1, removedAt, removedAt == nil ? nil : 2])
            }
            try db.execute(sql: """
                INSERT INTO schema_graph_state (profileID, versionToken, lastCheckedAt, objectCount, detailedCount, revision)
                VALUES (?, 'token', ?, 3, 3, 5)
                """, arguments: [profile, t2])
        }
        return queue
    }

    private func upgradedStore() throws -> BerryStore {
        let queue = try storeOfRelease122()
        try BerryStore.migrator.migrate(queue)
        let store = try BerryStore(path: ":memory:")
        try queue.backup(to: try #require(store.dbQueue))
        return store
    }

    private func keys(_ store: BerryStore) throws -> [String: [String]] {
        Dictionary(grouping: try store.currentSchemaKeyPairs(profileID: profile), by: \.keyID)
            .mapValues { $0.sorted { $0.position < $1.position }.map(\.ends.srcColumn) }
    }

    /// Until the connection is read again, the pairs of a named key belong
    /// together, and nothing of the history is lost or added.
    @Test func anUpgradedStoreKeepsItsHistoryAndGroupsNamedKeys() throws {
        let store = try upgradedStore()
        #expect(try store.schemaChangeMarks(profileID: profile).map(\.relationsRemoved) == [1, 0])
        #expect(try store.schemaRelations(profileID: profile, asOf: t1).count == 4)
        #expect(try store.currentSchemaObjects(profileID: profile).map(\.definition) == ["{}", "{}", "{}"])
        #expect(try Set(keys(store).map { Set($0.value) }) == [["order_id", "tenant_id"], ["parent_id"]])
        // An unchanged catalog must be listed once more, or the keys and
        // the sources of the views would never be read.
        #expect(try store.schemaGraphState(profileID: profile)?.versionToken == nil)
        #expect(try store.schemaViewSources(profileID: profile).isEmpty)
    }

    @Test func theFirstReadingAfterTheUpdateRecordsTheKeysAndNoChange() throws {
        let store = try upgradedStore()
        let listed = [
            pair("tenant_id", "tenant_id", of: "lines_order", key: "a"),
            pair("order_id", "id", of: "lines_order", key: "a", position: 1),
            pair("parent_id", "id", of: nil, key: "b"),
            // The earlier version kept one row for both keys that start with
            // `tenant_id`, so whether this one is new cannot be told.
            pair("tenant_id", "tenant_id", of: "lines_tenant", key: "c"),
        ]
        let first = try store.applySchemaListing(profileID: profile, objects: objects, relations: listed, now: t3)
        #expect(first.changeID == nil && first.relationsAdded == 0 && first.relationsRemoved == 0)
        #expect(first.keysRecorded && first.detailNeeded.isEmpty)
        #expect(try keys(store) == ["a": ["tenant_id", "order_id"], "b": ["parent_id"], "c": ["tenant_id"]])
        #expect(try store.schemaRelations(profileID: profile, asOf: t1).count == 5)
        #expect(try store.schemaGraphState(profileID: profile)?.revision == 6)

        let second = try store.applySchemaListing(profileID: profile, objects: objects, relations: listed, now: t3)
        #expect(!second.keysRecorded && second.changeID == nil)
        #expect(try store.schemaGraphState(profileID: profile)?.revision == 6)
    }

    /// A key that starts to be read in the same pass as the update is a
    /// change when nothing with its ends was there before.
    @Test func aKeyAddedBeforeTheFirstReadingAfterTheUpdateIsStillAChange() throws {
        let store = try upgradedStore()
        let outcome = try store.applySchemaListing(profileID: profile, objects: objects, relations: [
            pair("tenant_id", "tenant_id", of: "lines_order", key: "a"),
            pair("order_id", "id", of: "lines_order", key: "a", position: 1),
            pair("product_id", "id", of: "lines_product", key: "d", to: "products"),
        ], now: t3)
        #expect(outcome.relationsAdded == 1 && outcome.relationsRemoved == 1)
    }

    @Test func aSecondKeyOverTheSamePairIsAddedAndRemovedOnItsOwn() throws {
        let store = try BerryStore(path: ":memory:")
        let one = pair("tenant_id", "tenant_id", of: "one", key: "a")
        let two = pair("tenant_id", "tenant_id", of: "two", key: "b")
        _ = try store.applySchemaListing(profileID: profile, objects: objects, relations: [one], now: t1)
        let added = try store.applySchemaListing(profileID: profile, objects: objects, relations: [one, two], now: t2)
        #expect(added.relationsAdded == 1 && added.relationsRemoved == 0 && !added.keysRecorded)
        let removed = try store.applySchemaListing(profileID: profile, objects: objects, relations: [two], now: t3)
        #expect(removed.relationsAdded == 0 && removed.relationsRemoved == 1)
        #expect(try keys(store) == ["b": ["tenant_id"]])
    }

    /// An earlier version of the app deletes a connection without the tables
    /// it does not know, and writes relations without their key.
    @Test func whatAnEarlierVersionLeavesIsFoundWhenTheStoreOpens() throws {
        let path = NSTemporaryDirectory() + "berry-orphans-\(UUID().uuidString).sqlite"
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        let kept = UUID()
        do {
            let store = try BerryStore(path: path)
            for id in [profile, kept] {
                _ = try store.applySchemaListing(profileID: id, objects: objects, relations: [pair("note_id", "id", of: "", to: "notes")], now: t1)
                _ = try store.applySchemaViewSources(profileID: id, views: [.init(view: .init(database: "shop", name: "v"), sources: [])])
                try store.applySchemaRules(
                    profileID: id, rules: [SchemaRulesRecord(database: "shop", name: "lines", kind: "table", rules: "{}")], scope: nil
                )
            }
            #expect(try store.hasSchemaRelationsWithoutKey(profileID: kept))
            try store.write { try $0.execute(sql: "DELETE FROM schema_graph_state WHERE profileID = ?", arguments: [profile]) }
        }
        let store = try BerryStore(path: path)
        #expect(try store.schemaRules(profileID: profile).isEmpty && store.schemaViewSources(profileID: profile).isEmpty)
        #expect(try store.schemaRules(profileID: kept).count == 1 && store.schemaViewSources(profileID: kept).count == 1)
    }

    @Test func aKeyOfTwoColumnsCountsOnce() throws {
        let store = try BerryStore(path: ":memory:")
        let one = pair("note_id", "id", of: "note", key: "n", to: "notes")
        let first = try store.applySchemaListing(profileID: profile, objects: objects, relations: [one], now: t1)
        let two = [pair("tenant_id", "tenant_id", of: "k", key: "a"), pair("order_id", "id", of: "k", key: "a", position: 1)]
        let added = try store.applySchemaListing(profileID: profile, objects: objects, relations: [one] + two, now: t2)
        #expect(added.relationsAdded == 1)
        let removed = try store.applySchemaListing(profileID: profile, objects: objects, relations: [], now: t3)
        #expect(removed.relationsRemoved == 2)
        let lines = SchemaObjectKey(database: "shop", name: "lines", kind: "table")
        #expect(try store.schemaChangeMarks(profileID: profile, of: lines).map(\.relationsAdded) == [0, 1, 1])
        #expect(try store.schemaChangeMarks(profileID: profile, of: lines).map(\.relationsRemoved) == [2, 0, 0])
        // A listing leaves the counts of its change to the end of the pass.
        for outcome in [first, added, removed] {
            try store.recountSchemaChange(id: try #require(outcome.changeID), profileID: profile)
        }
        let marks = try store.schemaChangeMarks(profileID: profile)
        #expect(marks.map(\.relationsAdded) == [0, 1, 1])
        #expect(marks.map(\.relationsRemoved) == [2, 0, 0])
    }

    @Test func renamingAConstraintIsNoChange() throws {
        let store = try BerryStore(path: ":memory:")
        _ = try store.applySchemaListing(
            profileID: profile, objects: objects, relations: [pair("order_id", "id", of: "one", key: "a")], now: t1
        )
        let renamed = try store.applySchemaListing(
            profileID: profile, objects: objects, relations: [pair("order_id", "id", of: "two", key: "a")], now: t2
        )
        #expect(renamed.changeID == nil)
    }

    // MARK: - View sources

    private func view(_ name: String, in database: String? = "shop", reads: [String]) -> SchemaViewSources {
        SchemaViewSources(view: .init(database: database, name: name), sources: reads.map { .init(database: database, name: $0) })
    }

    @Test func viewSourcesAreReplacedAsAWhole() throws {
        let store = try BerryStore(path: ":memory:")
        let recent = view("recent", reads: ["lines", "orders"])
        #expect(try store.applySchemaViewSources(profileID: profile, views: [recent, view("empty", in: nil, reads: [])]))
        #expect(try Set(store.schemaViewSources(profileID: profile)) == [recent, view("empty", in: nil, reads: [])])
        let revision = try store.schemaGraphState(profileID: profile)?.revision

        // The order a catalog lists them in is not a change.
        #expect(try !store.applySchemaViewSources(profileID: profile, views: [
            view("empty", in: nil, reads: []), view("recent", reads: ["orders", "lines", "orders"]),
        ]))
        #expect(try store.schemaGraphState(profileID: profile)?.revision == revision)

        #expect(try store.applySchemaViewSources(profileID: profile, views: [recent]))
        #expect(try store.schemaViewSources(profileID: profile) == [recent])
        #expect(try store.schemaChangeMarks(profileID: profile).isEmpty)
    }

    @Test func viewSourcesGoWithTheirSchemaAndTheirProfile() throws {
        let store = try BerryStore(path: ":memory:")
        let kept = view("recent", reads: ["orders"])
        _ = try store.applySchemaViewSources(profileID: profile, views: [kept, view("old", in: "archive", reads: ["orders"])])
        try store.saveSchemaScope(profileID: profile, selectedSchemas: ["shop"], now: t2)
        #expect(try store.schemaViewSources(profileID: profile) == [kept])
        #expect(throws: ScopeChanged.self) {
            try store.applySchemaViewSources(profileID: profile, views: [], scope: PassScope(selectedSchemas: nil))
        }
        try store.deleteSchemaGraph(profileID: profile)
        #expect(try store.schemaViewSources(profileID: profile).isEmpty)
    }
}
