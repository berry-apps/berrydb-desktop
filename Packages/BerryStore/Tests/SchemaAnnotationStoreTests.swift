import Foundation
import GRDB
import Testing

@testable import BerryStore

@Suite("Stored names and descriptions of tables and columns")
struct SchemaAnnotationStoreTests {
    private struct Refused: Error {}

    private let profile = UUID()
    private let now = Date(timeIntervalSince1970: 86_400)

    private func makeStore(path: String = ":memory:") throws -> BerryStore {
        let store = try BerryStore(path: path)
        try store.save(ConnectionProfile(id: profile, driverID: "postgres", name: "Shop"))
        return store
    }

    private func entry(
        _ value: String, of name: String = "orders", column: String? = nil, field: String = "displayName", in database: String? = "public"
    ) -> SchemaAnnotationRecord {
        SchemaAnnotationRecord(
            profileID: profile, database: database, name: name, kind: "table", column: column, field: field, value: value,
            state: "confirmed", source: "person", author: "An", changedAt: now
        )
    }

    private func save(_ records: [SchemaAnnotationRecord], to id: UUID? = nil, catalog: String? = "shop", in store: BerryStore) throws {
        try store.changeSchemaAnnotations(profileID: id ?? profile, catalog: catalog) { _ in (save: records, delete: [], result: ()) }
    }

    private func values(of id: UUID? = nil, catalog: String? = "shop", in store: BerryStore) throws -> [String] {
        try store.schemaAnnotations(profileID: id ?? profile, catalog: catalog).map(\.value)
    }

    @Test func sameTableInTwoDatabasesOfOneConnection() throws {
        let store = try makeStore()
        try save([entry("Orders")], catalog: "shop", in: store)
        try save([entry("Old orders"), entry("Buyer", column: "customer")], catalog: "archive", in: store)

        #expect(try values(catalog: "shop", in: store) == ["Orders"])
        #expect(try values(catalog: "archive", in: store) == ["Old orders", "Buyer"])
        let catalogs = try store.annotatedCatalogs(profileID: profile)
        #expect(catalogs.map { $0.catalog } == ["archive", "shop"])
        #expect(catalogs.map { $0.count } == [2, 1])
        #expect(try store.annotatedCatalogs(profileID: UUID()).isEmpty)
    }

    @Test func savingTwiceKeepsOneRowPerField() throws {
        let store = try makeStore()
        try save([entry("Orders"), entry("What was sold", field: "description")], in: store)
        let first = try store.schemaAnnotations(profileID: profile, catalog: "shop")
        var renamed = try #require(first.last)
        renamed.value = "Sales"
        try save([renamed], in: store)

        let second = try store.schemaAnnotations(profileID: profile, catalog: "shop")
        #expect(second.map(\.id) == first.map(\.id))
        #expect(second.map(\.field) == ["description", "displayName"])
        #expect(second.map(\.value) == ["What was sold", "Sales"])
    }

    /// SQLite takes two NULLs in a unique index for different values.
    @Test func placesWithoutADatabaseSchemaOrColumnAreOnePlace() throws {
        let store = try makeStore()
        try save([entry("Orders", in: nil)], catalog: nil, in: store)
        #expect(throws: DatabaseError.self) { try save([entry("Sales", in: nil)], catalog: nil, in: store) }

        let stored = try #require(try store.schemaAnnotations(profileID: profile, catalog: nil).first)
        #expect(stored.value == "Orders")
        #expect(stored.catalog == nil && stored.database == nil && stored.column == nil)
        #expect(try values(catalog: nil, in: store).count == 1)
        #expect(try store.annotatedCatalogs(profileID: profile).map { $0.catalog } == [nil])
    }

    @Test func whatALaterVersionWroteIsKept() throws {
        let store = try makeStore()
        var later = entry("Status of the order", column: "status", field: "meaning")
        (later.kind, later.state, later.source) = ("sequence", "rejected", "team")
        (later.seenJSON, later.moreJSON) = (#"{"type":"int"}"#, #"{"reviewed_by":"Binh"}"#)
        try save([later], in: store)

        try store.changeSchemaAnnotations(profileID: profile, catalog: "shop") { (save: $0, delete: [], result: ()) }

        let stored = try #require(try store.schemaAnnotations(profileID: profile, catalog: "shop").first)
        #expect(stored.kind == "sequence" && stored.field == "meaning")
        #expect(stored.state == "rejected" && stored.source == "team")
        #expect(stored.seenJSON == later.seenJSON && stored.moreJSON == later.moreJSON)
    }

    @Test func anEntryMovesWithItsObject() throws {
        let store = try makeStore()
        try save([entry("Orders"), entry("Buyer", column: "customer"), entry("Bills", of: "invoices")], in: store)
        let before = try store.schemaAnnotations(profileID: profile, catalog: "shop")

        let moved = try store.changeSchemaAnnotations(profileID: profile, catalog: "shop") { entries in
            let ofOrders = entries.filter { $0.name == "orders" }.map { entry -> SchemaAnnotationRecord in
                var entry = entry
                entry.name = "sales"
                return entry
            }
            return (save: ofOrders, delete: [], result: ofOrders.count)
        }

        #expect(moved == 2)
        let after = try store.schemaAnnotations(profileID: profile, catalog: "shop")
        #expect(after.map(\.name) == ["invoices", "sales", "sales"])
        #expect(Set(after.map(\.id)) == Set(before.map(\.id)))
    }

    @Test func columnsThatSwapNamesKeepTheirTexts() throws {
        let store = try makeStore()
        try save([entry("First", column: "a"), entry("Second", column: "b")], in: store)

        try store.changeSchemaAnnotations(profileID: profile, catalog: "shop") { entries in
            let swapped = entries.map { entry -> SchemaAnnotationRecord in
                var entry = entry
                entry.column = entry.column == "a" ? "b" : "a"
                return entry
            }
            return (save: swapped, delete: [], result: ())
        }

        let after = try store.schemaAnnotations(profileID: profile, catalog: "shop")
        #expect(after.map(\.column) == ["a", "b"])
        #expect(after.map(\.value) == ["Second", "First"])
    }

    /// Nothing a person wrote is lost unless the caller names its entry.
    @Test func noTextIsOverwrittenUnasked() throws {
        let store = try makeStore()
        try save([entry("Orders"), entry("Bills", of: "invoices")], in: store)
        let before = try store.schemaAnnotations(profileID: profile, catalog: "shop")
        var overOther = before[0]
        overOther.name = "orders"
        var moved = before[1]
        moved.name = "sales"
        let new = entry("Sales", of: "sales")

        for records in [[entry("Sales")], [overOther], [new, new], [moved, new], [new, moved]] {
            #expect(throws: DatabaseError.self) { try save(records, in: store) }
            #expect(try store.schemaAnnotations(profileID: profile, catalog: "shop") == before)
        }
        #expect(throws: SchemaAnnotationRefusal.repeatedID) { try save([moved, before[1]], in: store) }
        #expect(try store.schemaAnnotations(profileID: profile, catalog: "shop") == before)

        // The place that an entry leaves is free.
        try save([entry("Orders again"), moved], in: store)
        #expect(try values(in: store) == ["Bills", "Orders again", "Orders"])
    }

    /// Which spellings are one name is for the caller to say.
    @Test func namesAreComparedAsTheyAreWritten() throws {
        let store = try makeStore()
        try save([entry("Upper", of: "Orders"), entry("Lower", of: "orders")], in: store)
        #expect(try values(in: store) == ["Upper", "Lower"])
        #expect(try values(catalog: "Shop", in: store).isEmpty)
    }

    @Test func aDateThatCannotBeReadAgainIsRefused() throws {
        let store = try makeStore()
        let first = Date(timeIntervalSince1970: -62_135_596_800), last = Date(timeIntervalSince1970: 253_402_300_799)
        for date in [first.addingTimeInterval(-1), last.addingTimeInterval(1), .distantFuture.addingTimeInterval(1e12)] {
            var record = entry("Orders")
            record.changedAt = date
            #expect(throws: SchemaAnnotationRefusal.date) { try save([entry("Bills", of: "invoices"), record], in: store) }
        }
        #expect(try values(in: store).isEmpty)

        for (name, date) in [("a", first), ("b", last)] {
            var record = entry(name, of: name)
            record.changedAt = date
            try save([record], in: store)
        }
        #expect(try values(in: store) == ["a", "b"])
    }

    @Test func aTextThatWouldBeCutIsRefused() throws {
        let store = try makeStore()
        for record in [entry("Orders", of: "orders\0x"), entry("a\0b"), entry("a", column: "\0")] {
            #expect(throws: SchemaAnnotationRefusal.text) { try save([record], in: store) }
        }
        #expect(try values(in: store).isEmpty)
    }

    /// They follow the connection, and tell that they were written elsewhere.
    @Test func entriesKeepThePlaceTheyWereWrittenAt() throws {
        let store = try makeStore()
        func connect(to host: String) throws -> String {
            let connection = ConnectionProfile(id: profile, driverID: "postgres", name: "Shop", host: host)
            try store.save(connection)
            return connection.placeFingerprint(database: "shop")
        }
        let old = try connect(to: "old.example")
        try save([entry("Orders"), entry("Bills", of: "invoices"), entry("Users", of: "users")], in: store)
        #expect(try store.schemaAnnotations(profileID: profile, catalog: "shop").map(\.place) == [old, old, old])

        let new = try connect(to: "new.example")
        #expect(new != old)
        #expect(try store.schemaAnnotations(profileID: profile, catalog: "shop").map(\.place) == [old, old, old])
        try store.changeSchemaAnnotations(profileID: profile, catalog: "shop") { entries in
            var (moved, confirmed) = (entries[0], entries[1])
            moved.name = "bills"
            confirmed.changedAt = now.addingTimeInterval(60)
            return (save: [moved, confirmed], delete: [], result: ())
        }
        let after = try store.schemaAnnotations(profileID: profile, catalog: "shop")
        #expect(after.map(\.name) == ["bills", "orders", "users"])
        #expect(after.map(\.place) == [old, new, old])
    }

    /// The IDs and names of another database, as when its texts are taken over.
    @Test func aChangeStaysInItsDatabase() throws {
        let store = try makeStore()
        try save([entry("Old orders")], catalog: "archive", in: store)
        let archived = try store.schemaAnnotations(profileID: profile, catalog: "archive")

        try store.changeSchemaAnnotations(profileID: profile, catalog: "shop") { entries in
            #expect(entries.isEmpty)
            return (save: archived, delete: archived.compactMap(\.id), result: ())
        }

        #expect(try store.schemaAnnotations(profileID: profile, catalog: "archive") == archived)
        let copied = try store.schemaAnnotations(profileID: profile, catalog: "shop")
        #expect(copied.map(\.value) == ["Old orders"] && copied.map(\.catalog) == ["shop"])
        #expect(copied.map(\.id) != archived.map(\.id))
    }

    @Test func failedChangeWritesNothing() throws {
        let store = try makeStore()
        try save([entry("Orders")], in: store)
        let before = try store.schemaAnnotations(profileID: profile, catalog: "shop")

        #expect(throws: Refused.self) {
            try store.changeSchemaAnnotations(profileID: profile, catalog: "shop") {
                _ -> (save: [SchemaAnnotationRecord], delete: [Int64], result: Int) in throw Refused()
            }
        }
        // The first record alone could be stored.
        #expect(throws: DatabaseError.self) {
            try store.changeSchemaAnnotations(profileID: profile, catalog: "shop") { entries in
                var moved = entries[0]
                moved.name = "invoices"
                return (save: [self.entry("Bills", of: "invoices"), moved], delete: [], result: ())
            }
        }
        #expect(try store.schemaAnnotations(profileID: profile, catalog: "shop") == before)
        // A connection that is not saved has none.
        #expect(throws: DatabaseError.self) { try save([entry("Orders")], to: UUID(), in: store) }
    }

    /// Each window has a store of its own on the same file.
    @Test func twoWindowsDoNotUndoEachOther() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite").path
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) } }
        let windows = [try makeStore(path: path), try BerryStore(path: path)]
        try save([entry("0")], in: windows[0])

        try await withThrowingTaskGroup(of: Void.self) { group in
            for window in windows {
                group.addTask { [profile] in
                    for _ in 0..<20 {
                        try window.changeSchemaAnnotations(profileID: profile, catalog: "shop") { entries in
                            var next = entries[0]
                            next.value = String((Int(next.value) ?? 0) + 1)
                            return (save: [next], delete: [], result: ())
                        }
                    }
                }
            }
            try await group.waitForAll()
        }

        #expect(try values(in: windows[1]) == ["40"])
    }

    /// The names of `blog` are of `blog`, whichever database the connection
    /// opens by itself.
    @Test func thePlaceOfANameHasItsOwnDatabase() throws {
        let store = try makeStore()
        for own in ["shop", "blog"] {
            let connection = ConnectionProfile(id: profile, driverID: "postgres", name: "Shop", host: "db.example", database: own)
            try store.save(connection)
            try save([entry(own, of: own)], catalog: "blog", in: store)
            let places = try store.schemaAnnotations(profileID: profile, catalog: "blog").map(\.place)
            #expect(Set(places) == [connection.placeFingerprint(database: "blog")])
        }
        try save([entry("Orders")], catalog: "shop", in: store)
        let ofShop = try store.schemaAnnotations(profileID: profile, catalog: "shop").first?.place
        #expect(try store.schemaAnnotations(profileID: profile, catalog: "blog").allSatisfy { $0.place != ofShop })
    }

    @Test func renamingTheConnectionKeepsItsNames() throws {
        let store = try makeStore()
        try save([entry("Orders"), entry("Buyer", column: "customer")], in: store)
        let before = try store.schemaAnnotations(profileID: profile, catalog: "shop")
        try store.save(ConnectionProfile(id: profile, driverID: "postgres", name: "Renamed"))
        #expect(try store.schemaAnnotations(profileID: profile, catalog: "shop") == before)
    }

    @Test func deletingTheStoredSchemaKeepsTheNames() throws {
        let store = try makeStore()
        let object = SchemaListedObject(database: "public", name: "orders", kind: "table", fingerprint: "v1")
        _ = try store.applySchemaListing(profileID: profile, objects: [object], relations: [], now: now)
        try save([entry("Orders")], in: store)
        try store.deleteSchemaGraph(profileID: profile)
        #expect(try values(in: store) == ["Orders"])
    }

    /// An entry can be deleted, and its ID is not given to another one.
    @Test func aDeletedEntryIsGone() throws {
        let store = try makeStore()
        try save([entry("Orders")], in: store)
        let id = try #require(try store.schemaAnnotations(profileID: profile, catalog: "shop").first?.id)
        try store.changeSchemaAnnotations(profileID: profile, catalog: "shop") { _ in (save: [], delete: [id], result: ()) }
        #expect(try values(in: store).isEmpty)

        try save([entry("Bills", of: "invoices")], in: store)
        #expect(try store.schemaAnnotations(profileID: profile, catalog: "shop").first?.id != id)
    }

    @Test func contentsCountTheNames() throws {
        let store = try makeStore()
        try save([entry("Orders"), entry("Buyer", column: "customer")], catalog: "shop", in: store)
        try save([entry("Old orders")], catalog: "archive", in: store)
        #expect(try store.contents(ofConnection: profile).annotations == 3)
        #expect(try store.contents(ofConnection: UUID()).annotations == 0)
        #expect((try store.contents(ofConnection: profile) + store.contents(ofConnection: profile)).annotations == 6)
    }

    /// The row of the connection alone is deleted, as by an earlier version of
    /// the app, which does not know the table.
    @Test func deletingTheConnectionDeletesItsNames() throws {
        let store = try makeStore(), blog = UUID(), wiki = UUID()
        for id in [blog, wiki] { try store.save(ConnectionProfile(id: id, driverID: "postgres", name: "Blog")) }
        for id in [profile, blog, wiki] { try save([entry("Orders")], to: id, in: store) }

        try store.deleteProfile(id: profile)
        try store.write { try $0.execute(sql: "DELETE FROM connection_profile WHERE id = ?", arguments: [blog]) }

        #expect(try values(of: profile, in: store).isEmpty)
        #expect(try values(of: blog, in: store).isEmpty)
        #expect(try values(of: wiki, in: store) == ["Orders"])
    }
}
