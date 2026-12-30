import AppKit
import BerryDriverKit
import BerryDriverSQLite
import BerryGraph
import BerryStore
import Foundation
import SQLite3
import Testing

@testable import BerryUI

/// The sample database file and the profile that opens it. Every test works
/// in a temporary data folder and store.
@MainActor
@Suite("Sample database", .serialized)
struct SampleDatabaseTests {
    private let store = TemporaryStoreFile()

    private func makeDataDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SampleDatabaseTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Every table of the sample database, with the number of its rows.
    private static let rowCounts: [(table: String, count: Int)] = [
        ("addresses", 50), ("categories", 12), ("customers", 40), ("order_items", 300),
        ("orders", 120), ("payments", 117), ("product_suppliers", 34), ("products", 24),
        ("reviews", 36), ("shipment_items", 266), ("shipments", 112), ("suppliers", 8),
    ]

    /// Every row of `sql`, each column rendered as text.
    private func rows(_ sql: String, in url: URL) throws -> [[String]] {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw SampleDatabase.BuildError(message: "open failed")
        }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SampleDatabase.BuildError(message: String(cString: sqlite3_errmsg(db)))
        }
        var result: [[String]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            result.append((0..<sqlite3_column_count(statement)).map { column in
                sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "NULL"
            })
        }
        return result
    }

    private func count(_ table: String, in url: URL) throws -> Int {
        Int(try rows("SELECT count(*) FROM \(table)", in: url)[0][0]) ?? -1
    }

    /// The schema and every row of every table, in a fixed order.
    private func dump(_ url: URL) throws -> [[String]] {
        var all = try rows("SELECT type, name, sql FROM sqlite_master ORDER BY type, name", in: url)
        for (table, _) in Self.rowCounts {
            // The first two columns order every table: `id` is unique where
            // there is one, and `product_suppliers` has a key of two columns.
            all += try rows("SELECT * FROM \(table) ORDER BY 1, 2", in: url)
        }
        all += try rows("SELECT * FROM product_revenue ORDER BY product_id", in: url)
        return all
    }

    /// Runs `sql` on the store file, beside the connections the app holds
    /// on it, waiting while one of them writes.
    private func alterStore(_ sql: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(store.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            throw SampleDatabase.BuildError(message: "open failed")
        }
        sqlite3_busy_timeout(db, 10_000)
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw SampleDatabase.BuildError(message: String(cString: sqlite3_errmsg(db)))
        }
    }

    @Test func theBundledScriptBuildsAValidStore() throws {
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = SampleDatabase.fileURL(in: directory)

        try SampleDatabase.ensureFile(at: url, script: SampleDatabase.script())

        #expect(url.lastPathComponent == "BerryDB Sample 2.sqlite")
        #expect(url.deletingLastPathComponent().lastPathComponent == "Samples")
        #expect(try rows("PRAGMA quick_check", in: url) == [["ok"]])
        #expect(try rows("PRAGMA foreign_key_check", in: url).isEmpty)
        let objects = try rows(
            "SELECT type, name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name", in: url
        )
        #expect(objects.filter { $0[0] == "table" }.map { $0[1] } == Self.rowCounts.map { $0.table })
        #expect(objects.filter { $0[0] == "view" }.map { $0[1] } == ["product_revenue"])
        #expect(objects.filter { $0[0] == "index" }.count == 13)
        for (table, expected) in Self.rowCounts {
            #expect(try count(table, in: url) == expected, "\(table)")
        }
        let statuses = try rows("SELECT DISTINCT status FROM orders ORDER BY status", in: url).map { $0[0] }
        #expect(statuses == ["cancelled", "delivered", "pending", "shipped"])
        #expect(try rows("SELECT email FROM customers WHERE email NOT LIKE '%@example.com'", in: url).isEmpty)
        #expect(try count("product_revenue", in: url) == 24)
        // Only the final file is left in the folder: no temporary build file
        // and no rollback journal.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        #expect(leftovers == ["BerryDB Sample 2.sqlite"])
    }

    /// The keys show every kind of relationship: a table that refers to
    /// itself, two keys to one table, a key of two columns, a link table, and
    /// each delete rule the file uses.
    @Test func theForeignKeysAreTheIntendedOnes() throws {
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = SampleDatabase.fileURL(in: directory)
        try SampleDatabase.ensureFile(at: url, script: SampleDatabase.script())

        // One row per referencing column. The last value is the column's
        // place in its key: only the key of two columns has a second.
        let keys = try rows(
            """
            SELECT m.name || '.' || f."from", f."table" || '.' || f."to", f.on_delete, f.seq + 1
            FROM sqlite_master m
            JOIN pragma_foreign_key_list(m.name) f
            WHERE m.type = 'table'
            ORDER BY m.name, f."from"
            """, in: url
        )
        #expect(keys == [
            ["addresses.customer_id", "customers.id", "CASCADE", "1"],
            ["categories.parent_id", "categories.id", "SET NULL", "1"],
            ["order_items.order_id", "orders.id", "CASCADE", "1"],
            ["order_items.product_id", "products.id", "NO ACTION", "1"],
            ["orders.billing_address_id", "addresses.id", "NO ACTION", "1"],
            ["orders.customer_id", "customers.id", "NO ACTION", "1"],
            ["orders.shipping_address_id", "addresses.id", "NO ACTION", "1"],
            ["payments.order_id", "orders.id", "CASCADE", "1"],
            ["product_suppliers.product_id", "products.id", "CASCADE", "1"],
            ["product_suppliers.supplier_id", "suppliers.id", "CASCADE", "1"],
            ["products.category_id", "categories.id", "NO ACTION", "1"],
            ["reviews.customer_id", "customers.id", "SET NULL", "1"],
            ["reviews.product_id", "products.id", "CASCADE", "1"],
            ["shipment_items.order_id", "order_items.order_id", "NO ACTION", "1"],
            ["shipment_items.product_id", "order_items.product_id", "NO ACTION", "2"],
            ["shipment_items.shipment_id", "shipments.id", "CASCADE", "1"],
            ["shipments.order_id", "orders.id", "CASCADE", "1"],
        ])
        let optional = try rows(
            """
            SELECT m.name || '.' || c.name
            FROM sqlite_master m
            JOIN pragma_table_info(m.name) c
            JOIN pragma_foreign_key_list(m.name) f ON f."from" = c.name
            WHERE m.type = 'table' AND c."notnull" = 0
            ORDER BY 1
            """, in: url
        ).map { $0[0] }
        #expect(optional == ["categories.parent_id", "orders.billing_address_id", "reviews.customer_id"])
    }

    /// Rules of the store that no key or check enforces. Each query returns
    /// the rows that break its rule.
    private static let violations: [(rule: String, query: String)] = [
        ("a payment is the sum of the order's lines", """
            SELECT p.order_id FROM payments p JOIN order_items i ON i.order_id = p.order_id
            GROUP BY p.order_id HAVING p.amount <> ROUND(SUM(i.quantity * i.unit_price), 2)
            """),
        ("only cancelled orders are refunded, and all that were paid", """
            SELECT o.id FROM orders o JOIN payments p ON p.order_id = o.id
            WHERE (o.status = 'cancelled') <> (p.refunded_at IS NOT NULL)
            """),
        ("the revenue view adds up to the payments of delivered orders", """
            SELECT 1 WHERE (SELECT ROUND(SUM(revenue), 2) FROM product_revenue) <> (
                SELECT ROUND(SUM(p.amount), 2) FROM payments p
                JOIN orders o ON o.id = p.order_id WHERE o.status = 'delivered'
            )
            """),
        ("an order uses its own customer's addresses", """
            SELECT o.id FROM orders o
            JOIN addresses a ON a.id IN (o.shipping_address_id, o.billing_address_id)
            WHERE a.customer_id <> o.customer_id
            """),
        ("a customer's city is that of the home address", """
            SELECT c.id FROM customers c JOIN addresses a ON a.id = c.id
            WHERE a.customer_id <> c.id OR a.city <> c.city
            """),
        ("a parcel holds lines of its own order", """
            SELECT i.id FROM shipment_items i JOIN shipments s ON s.id = i.shipment_id
            WHERE i.order_id <> s.order_id
            """),
        ("no line is sent more than once", """
            SELECT i.id FROM order_items i
            JOIN shipment_items s ON s.order_id = i.order_id AND s.product_id = i.product_id
            GROUP BY i.id HAVING SUM(s.quantity) > i.quantity
            """),
        ("shipped and delivered orders were sent in full", """
            SELECT i.id FROM order_items i JOIN orders o ON o.id = i.order_id
            LEFT JOIN shipment_items s ON s.order_id = i.order_id AND s.product_id = i.product_id
            WHERE o.status IN ('shipped', 'delivered')
            GROUP BY i.id HAVING COALESCE(SUM(s.quantity), 0) <> i.quantity
            """),
        ("nothing of a cancelled order was sent", """
            SELECT o.id FROM orders o JOIN shipments s ON s.order_id = o.id WHERE o.status = 'cancelled'
            """),
        ("an order is delivered once all its parcels are", """
            SELECT o.id FROM orders o JOIN shipments s ON s.order_id = o.id
            WHERE o.status IN ('shipped', 'delivered')
            GROUP BY o.id HAVING (o.status = 'delivered') <> (COUNT(*) = COUNT(s.delivered_at))
            """),
        ("customers sign up before they order", """
            SELECT o.id FROM orders o JOIN customers c ON c.id = o.customer_id WHERE o.ordered_at <= c.created_at
            """),
        ("orders are paid after they are placed", """
            SELECT o.id FROM orders o JOIN payments p ON p.order_id = o.id WHERE p.paid_at <= o.ordered_at
            """),
        ("parcels leave after the payment", """
            SELECT s.id FROM shipments s LEFT JOIN payments p ON p.order_id = s.order_id
            WHERE p.id IS NULL OR s.shipped_at <= p.paid_at
            """),
        ("a reviewer had received the product", """
            SELECT r.id FROM reviews r WHERE r.customer_id IS NOT NULL AND NOT EXISTS (
                SELECT 1 FROM orders o
                JOIN shipments s ON s.order_id = o.id
                JOIN shipment_items i ON i.shipment_id = s.id
                WHERE o.customer_id = r.customer_id AND i.product_id = r.product_id
                    AND s.delivered_at < r.created_at
            )
            """),
        ("every product has a supplier", """
            SELECT id FROM products WHERE id NOT IN (SELECT product_id FROM product_suppliers)
            """),
        ("the store buys for less than it sells", """
            SELECT p.id FROM products p JOIN product_suppliers s ON s.product_id = p.id WHERE s.unit_cost >= p.price
            """),
        ("supplier addresses use the reserved domain", """
            SELECT id FROM suppliers WHERE email NOT LIKE '%.example.org'
            """),
    ]

    @Test func theRowsAgreeWithEachOther() throws {
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = SampleDatabase.fileURL(in: directory)
        try SampleDatabase.ensureFile(at: url, script: SampleDatabase.script())

        for (rule, query) in Self.violations {
            #expect(try rows(query, in: url).isEmpty, "\(rule)")
        }
    }

    /// Rows that make a first join, filter or LEFT JOIN worth running.
    @Test func thereAreUnusualRowsToFind() throws {
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = SampleDatabase.fileURL(in: directory)
        try SampleDatabase.ensureFile(at: url, script: SampleDatabase.script())

        let withoutOrders = try rows(
            "SELECT id FROM customers WHERE id NOT IN (SELECT customer_id FROM orders) ORDER BY id", in: url
        )
        #expect(withoutOrders == [["37"], ["38"], ["39"], ["40"]])
        let unpaid = try rows(
            "SELECT id, status FROM orders WHERE id NOT IN (SELECT order_id FROM payments) ORDER BY id", in: url
        )
        #expect(unpaid == [["31", "cancelled"], ["73", "cancelled"], ["118", "pending"]])
        let partlySent = try rows(
            """
            SELECT o.id, COUNT(i.id), COUNT(s.id) FROM orders o
            JOIN order_items i ON i.order_id = o.id
            LEFT JOIN shipment_items s ON s.order_id = i.order_id AND s.product_id = i.product_id
            GROUP BY o.id HAVING COUNT(s.id) > 0 AND COUNT(s.id) < COUNT(i.id)
            """, in: url
        )
        #expect(partlySent == [["115", "4", "2"]])
        let inTwoParcels = try rows(
            "SELECT order_id FROM shipments GROUP BY order_id HAVING COUNT(*) > 1 ORDER BY order_id", in: url
        )
        #expect(inTwoParcels == [["23"], ["47"], ["66"], ["91"], ["111"]])
        let refunds = try rows("SELECT COUNT(refunded_at) FROM payments", in: url)
        #expect(refunds == [["6"]])
        let kettleSuppliers = try rows("SELECT supplier_id FROM product_suppliers WHERE product_id = 5 ORDER BY 1", in: url)
        #expect(kettleSuppliers == [["1"], ["2"], ["3"]])
        let withoutReviews = try rows(
            "SELECT id FROM products WHERE id NOT IN (SELECT product_id FROM reviews) ORDER BY id", in: url
        )
        #expect(withoutReviews == [["7"], ["14"]])
        let bestSeller = try rows("SELECT * FROM product_revenue ORDER BY revenue DESC LIMIT 1", in: url)
        #expect(bestSeller == [["19", "Cinder Camp Stove", "Camping", "11", "989.89"]])
    }

    @Test func twoBuildsHoldTheSameSchemaAndRows() throws {
        let first = try makeDataDirectory()
        let second = try makeDataDirectory()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let script = try SampleDatabase.script()
        try SampleDatabase.ensureFile(at: SampleDatabase.fileURL(in: first), script: script)
        try SampleDatabase.ensureFile(at: SampleDatabase.fileURL(in: second), script: script)

        let firstDump = try dump(SampleDatabase.fileURL(in: first))
        #expect(firstDump.count > 1_000)
        #expect(firstDump == (try dump(SampleDatabase.fileURL(in: second))))
    }

    @Test func anExistingFileIsKept() throws {
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = SampleDatabase.fileURL(in: directory)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let edited = Data("changed by the user".utf8)
        try edited.write(to: url)

        try SampleDatabase.ensureFile(at: url, script: SampleDatabase.script())

        #expect(try Data(contentsOf: url) == edited)
    }

    @Test func aFailingScriptLeavesNoFile() throws {
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = SampleDatabase.fileURL(in: directory)

        #expect(throws: SampleDatabase.BuildError.self) {
            try SampleDatabase.ensureFile(at: url, script: "CREATE TABLE t (id INTEGER); INSERT INTO missing VALUES (1);")
        }

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        #expect(leftovers.isEmpty)
    }

    @Test func theProfileIsCreatedOnceAndReused() throws {
        defer { store.remove() }
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = SampleDatabase.fileURL(in: directory)
        let viewModel = try WorkspaceViewModel(storePath: store.path)

        let created = try #require(viewModel.sampleDatabaseProfile(at: url))
        let reused = try #require(viewModel.sampleDatabaseProfile(at: url))

        #expect(reused.id == created.id)
        #expect(viewModel.profiles.count == 1)
        #expect(created.driver == .sqlite)
        #expect(created.name == L("Sample Database"))
        #expect(created.filePath == url.path)
        #expect(created.fileBookmark == nil)
    }

    @Test func aProfileSavedWithTheResolvedPathIsReused() throws {
        defer { store.remove() }
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = SampleDatabase.fileURL(in: directory)
        try SampleDatabase.ensureFile(at: url, script: SampleDatabase.script())
        let viewModel = try WorkspaceViewModel(storePath: store.path)
        let existing = ConnectionProfile(
            driverID: "sqlite", name: "Renamed by hand", filePath: url.resolvingSymlinksInPath().path
        )
        viewModel.save(profile: existing, secrets: .init())

        let found = try #require(viewModel.sampleDatabaseProfile(at: url))

        #expect(found.id == existing.id)
        #expect(viewModel.profiles.count == 1)
    }

    /// Version 1.2.2 built a file with four tables. A person who has it gets
    /// the larger store beside it, and keeps every change made to the old one.
    @Test func theSampleOfAnEarlierVersionIsLeftAlone() async throws {
        defer { store.remove() }
        DriverRegistry.register(SQLiteDriver.self)
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = SampleDatabase.fileURL(in: directory).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = folder.appendingPathComponent("BerryDB Sample.sqlite")
        let content = Data("changed by a person".utf8)
        try content.write(to: old)
        let viewModel = try WorkspaceViewModel(storePath: store.path)
        viewModel.save(
            profile: ConnectionProfile(driverID: "sqlite", name: L("Sample Database"), filePath: old.path), secrets: .init()
        )

        await viewModel.openSampleDatabase(dataDirectory: directory)

        #expect(try Data(contentsOf: old) == content)
        #expect(Set(viewModel.profiles.map(\.name))
            == [L("Sample Database"), L("Sample Database") + " 2", "Sample Database (Next Schema Version)"])
        #expect(viewModel.objects.contains { $0.name == "shipments" })
        viewModel.disconnect()
    }

    @Test func openingTheSampleConnectsAndSecondOpenReusesTheProfile() async throws {
        defer { store.remove() }
        DriverRegistry.register(SQLiteDriver.self)
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let viewModel = try WorkspaceViewModel(storePath: store.path)

        await viewModel.openSampleDatabase(dataDirectory: directory)

        #expect(viewModel.errorMessage == nil)
        #expect(viewModel.session != nil)
        #expect(viewModel.isConnecting == false)
        // The two versions are told apart by their names in the list.
        #expect(viewModel.profiles.map(\.name) == [L("Sample Database"), "Sample Database (Next Schema Version)"])
        let profile = try #require(viewModel.profiles.first)
        #expect(viewModel.activeProfileID == profile.id)
        #expect(Set(viewModel.objects.map(\.name)).isSuperset(of: ["customers", "orders", "order_items", "products"]))
        #expect(viewModel.profiles.map { SampleDatabase.edition(of: $0, in: directory) } == [.store, .later])

        viewModel.disconnect()
        await viewModel.openSampleDatabase(dataDirectory: directory)

        #expect(viewModel.profiles.count == 2)
        #expect(viewModel.activeProfileID == profile.id)
        #expect(viewModel.session != nil)
        viewModel.disconnect()
    }

    /// Gives every question the same answer and keeps what was asked.
    @MainActor
    private final class Questions {
        let answer: UnsavedWork.Answer
        var works: [UnsavedWork] = []

        init(answer: UnsavedWork.Answer) { self.answer = answer }

        func ask(_ work: UnsavedWork, _ window: NSWindow?, _ reply: @escaping @MainActor (UnsavedWork.Answer) -> Void) {
            works.append(work)
            reply(answer)
        }
    }

    // MARK: - The later version

    /// The second sample holds the same rows and differs in its schema by a
    /// new column, a changed type and a removed index.
    @Test func theLaterVersionDiffersByAColumnATypeAndAnIndex() throws {
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = SampleDatabase.fileURL(in: directory)
        let later = SampleDatabase.fileURL(.later, in: directory)
        try SampleDatabase.ensureFile(at: first, script: SampleDatabase.script())
        try SampleDatabase.ensureFile(at: later, script: SampleDatabase.script(.later))

        #expect(later.lastPathComponent != first.lastPathComponent)
        #expect(later.deletingLastPathComponent() == first.deletingLastPathComponent())
        #expect(try rows("PRAGMA quick_check", in: later) == [["ok"]])
        #expect(try rows("PRAGMA foreign_key_check", in: later).isEmpty)
        for (table, expected) in Self.rowCounts {
            #expect(try count(table, in: later) == expected, "\(table)")
        }
        func columns(_ table: String, in url: URL) throws -> [[String]] {
            try rows("SELECT name, type FROM pragma_table_info('\(table)') ORDER BY cid", in: url)
        }
        func indexes(in url: URL) throws -> [String] {
            try rows("SELECT name FROM sqlite_master WHERE type = 'index' AND sql IS NOT NULL ORDER BY name", in: url).map { $0[0] }
        }
        #expect(try columns("customers", in: later) == (try columns("customers", in: first)) + [["phone", "TEXT"]])
        #expect(try columns("reviews", in: first).contains(["rating", "INTEGER"]))
        #expect(try columns("reviews", in: later).contains(["rating", "REAL"]))
        let laterIndexes = try indexes(in: later)
        #expect(try indexes(in: first).filter { !laterIndexes.contains($0) } == ["orders_billing_address_id"])
        #expect(laterIndexes.count == 12)
        #expect(try rows("SELECT typeof(rating), count(*) FROM reviews GROUP BY 1", in: later) == [["real", "36"]])
    }

    // MARK: - The recorded history

    private func groups(of mark: SchemaChangeRecord, in viewModel: WorkspaceViewModel) async throws -> [SchemaChangeGroup] {
        var groups = SchemaChangeGroups()
        var cursor: String?
        repeat {
            let page = try await viewModel.timelineEntries(of: try #require(mark.id), from: cursor)
            groups.append(page.entries)
            cursor = page.next
        } while cursor != nil
        return groups.groups
    }

    /// The entries of the recorded history, newest first, for the message of a
    /// test that finds another number of them.
    private func entries(in viewModel: WorkspaceViewModel) async throws -> [String] {
        var entries: [String] = []
        for mark in try await viewModel.timelineSnapshots() {
            let changes = try await groups(of: mark, in: viewModel).map { group in
                "\(group.id.name) \(group.change.map { "\($0)" } ?? "kept") \(group.rows)"
            }
            entries.append("\(mark.at): \(changes.joined(separator: "; "))")
        }
        return entries
    }

    /// The first sample opens with a history that shows an added, a changed
    /// and a removed item, every entry of it before the moment it was
    /// written, and the pass over the file itself finds nothing changed.
    @Test func theFirstSampleOpensWithARecordedHistory() async throws {
        defer { store.remove() }
        DriverRegistry.register(SQLiteDriver.self)
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let viewModel = try WorkspaceViewModel(storePath: store.path)

        await viewModel.openSampleDatabase(dataDirectory: directory)
        await viewModel.harvestGraphNow()

        let marks = try await viewModel.timelineSnapshots()
        try #require(marks.count == 3)
        let end = try #require(SampleDatabase.seededHistoryEnd(of: marks))
        #expect(abs(end.timeIntervalSinceNow) < 120)
        #expect(marks.allSatisfy { $0.at < end })
        #expect(marks.map { Int((end.timeIntervalSince($0.at) / 86_400).rounded()) } == [4, 18, 40])
        // The pass over the sample itself finds the recorded schema, and
        // the line names no check of four days ago, which nobody made.
        #expect(viewModel.schemaCheck == .recorded)

        let newest = try await groups(of: marks[0], in: viewModel)
        func group(_ name: String) throws -> SchemaChangeGroup { try #require(newest.first { $0.id.name == name }) }
        #expect(try group("shipments").change == .added)
        #expect(try group("newsletter_signups").change == .removed)
        #expect(try group("products").rows == [
            SchemaChangeRow(kind: .changed, subject: .column("price"), attributes: [
                .init(name: .type, before: .text("INTEGER"), after: .text("REAL")),
            ]),
        ])
        #expect(try group("orders").rows == [
            SchemaChangeRow(kind: .removed, subject: .column("note")),
            SchemaChangeRow(kind: .changed, subject: .index("orders_customer_id"), attributes: [
                .init(name: .columns, before: .text("customer_id, ordered_at"), after: .text("customer_id")),
            ]),
            SchemaChangeRow(kind: .added, subject: .index("orders_status_ordered_at"), attributes: [
                .init(name: .columns, before: .none, after: .text("status, ordered_at")),
            ]),
            SchemaChangeRow(kind: .removed, subject: .index("orders_ordered_at")),
        ])
        #expect(try group("suppliers").rows == [SchemaChangeRow(kind: .added, subject: .column("email"))])
        #expect(try group("shipments").rows == [SchemaChangeRow(kind: .added, subject: .foreignKey("order_id → orders.id"))])

        let middle = try await groups(of: marks[1], in: viewModel)
        #expect(middle.map(\.id.name) == ["customers", "product_revenue", "reviews"])
        #expect(middle.map(SchemaChangeText.caption(of:)) == [L("Table changed"), L("View added"), L("Table added")])
        #expect(try await groups(of: marks[2], in: viewModel).count == 10)

        // No folder of earlier states is left beside the samples.
        let left = try FileManager.default.contentsOfDirectory(atPath: SampleDatabase.fileURL(in: directory).deletingLastPathComponent().path)
        #expect(left.sorted() == ["BerryDB Sample 2 Later.sqlite", "BerryDB Sample 2.sqlite"])

        // Opening it again records nothing twice.
        viewModel.disconnect()
        await viewModel.openSampleDatabase(dataDirectory: directory)
        await viewModel.harvestGraphNow()
        #expect(try await viewModel.timelineSnapshots().count == 3)
        if case let .unchanged(since)? = viewModel.schemaCheck {
            #expect(abs(since.timeIntervalSinceNow) < 120)
        } else {
            Issue.record("the second visit compares with the check of the first: \(String(describing: viewModel.schemaCheck))")
        }
        viewModel.disconnect()
    }

    /// The history is whole when its recording returns: a rule left unread
    /// would be found by the first check of the sample, as a fourth change.
    @Test func theRecordedHistoryHoldsTheRulesOfEveryObject() async throws {
        defer { store.remove() }
        DriverRegistry.register(SQLiteDriver.self)
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let viewModel = try WorkspaceViewModel(storePath: store.path)
        let stored = try #require(viewModel.store)
        let url = SampleDatabase.fileURL(in: directory)
        try SampleDatabase.ensureFile(at: url, script: SampleDatabase.script())
        let profile = try #require(viewModel.sampleDatabaseProfile(at: url))

        try await SampleDatabase.recordHistory(
            profileID: profile.id, store: stored, script: SampleDatabase.script(), endingAt: Date(),
            beside: url, passGate: HarvestPassGate()
        )

        #expect(try stored.schemaObjectsByRules(profileID: profile.id).filter { !$0.hasRules }.map(\.object.name) == [])
        let state = try #require(try stored.schemaGraphState(profileID: profile.id))
        #expect(state.rulesCheckedAt == state.lastCheckedAt)
        #expect(try stored.schemaChangeMarks(profileID: profile.id).count == 3)
    }

    /// Two windows that open the sample at the same moment record its
    /// history once, and neither removes what the other is writing.
    @Test func twoWindowsOpeningTheSampleRecordItsHistoryOnce() async throws {
        defer { store.remove() }
        DriverRegistry.register(SQLiteDriver.self)
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try WorkspaceViewModel(storePath: store.path)
        let url = SampleDatabase.fileURL(in: directory)
        try SampleDatabase.ensureFile(at: url, script: SampleDatabase.script())
        let profile = try #require(first.sampleDatabaseProfile(at: url))
        let second = try WorkspaceViewModel(storePath: store.path)

        let one = Task { await first.connect(profile: profile, dataDirectory: directory) }
        let other = Task { await second.connect(profile: profile, dataDirectory: directory) }
        await one.value
        await other.value
        await first.harvestGraphNow()

        #expect(first.session != nil && second.session != nil)
        let marks = try #require(first.store).schemaChangeMarks(profileID: profile.id)
        #expect(marks.count == 3)
        #expect(SampleDatabase.seededHistoryEnd(of: marks) != nil)
        first.disconnect()
        second.disconnect()
    }

    /// A recording that fails half way leaves nothing of itself, so the
    /// connection opens with the record of its own first check, and it is
    /// not tried again at every connect of the same run: each try builds
    /// three files and reads them.
    @Test func aFailedRecordingLeavesNothingAndIsNotTriedAgain() async throws {
        defer { store.remove() }
        DriverRegistry.register(SQLiteDriver.self)
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let viewModel = try WorkspaceViewModel(storePath: store.path)
        let stored = try #require(viewModel.store)
        // The store takes the first change of the history and refuses the
        // second.
        try alterStore("""
            CREATE TRIGGER one_change BEFORE INSERT ON schema_change WHEN (SELECT count(*) FROM schema_change) > 0
            BEGIN SELECT RAISE(ABORT, 'refused'); END;
            """)

        await viewModel.openSampleDatabase(dataDirectory: directory)
        await viewModel.harvestGraphNow()

        let profile = try #require(viewModel.profiles.first { $0.id == viewModel.activeProfileID })
        let marks = try stored.schemaChangeMarks(profileID: profile.id)
        try #require(marks.count == 1)
        #expect(abs(marks[0].at.timeIntervalSinceNow) < 120)
        #expect(viewModel.errorMessage == nil)

        // A second try would remove that record and leave a later one.
        viewModel.disconnect()
        await viewModel.closingGraphWork?.value
        await viewModel.connect(profile: profile, dataDirectory: directory)
        await viewModel.harvestGraphNow()
        #expect(try stored.schemaChangeMarks(profileID: profile.id).map(\.at) == marks.map(\.at))
        viewModel.disconnect()
    }

    /// A pass over `file` for a profile, as a build without the recorded
    /// history made on connecting.
    private func check(_ file: URL, for profileID: UUID, in store: BerryStore) async throws {
        let driver = try #require(DriverRegistry.driverType(for: .sqlite))
        let connection = try await driver.init().connect(.sqlite(path: file.path))
        let introspector = connection.introspector
        let coordinator = HarvestCoordinator(store: store, introspector: { _ in introspector })
        let outcome = await coordinator.request(.userAction, for: profileID)
        // The rules are read after the outcome.
        await coordinator.waitUntilIdle(profileID: profileID)
        await connection.close()
        guard case .updated = outcome else {
            Issue.record("the pass did not complete: \(outcome)")
            return
        }
    }

    /// A sample that an earlier build made and checked holds only the record
    /// of that first check. It gets the recorded history when it is
    /// connected, dated from then and not from the day the file was made, so
    /// the details are within what the store keeps.
    @Test func aSampleCheckedByAnEarlierBuildGetsTheHistoryOnConnecting() async throws {
        defer { store.remove() }
        DriverRegistry.register(SQLiteDriver.self)
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let viewModel = try WorkspaceViewModel(storePath: store.path)
        let url = SampleDatabase.fileURL(in: directory)
        try SampleDatabase.ensureFile(at: url, script: SampleDatabase.script())
        try FileManager.default.setAttributes([.creationDate: Date().addingTimeInterval(-200 * 86_400)], ofItemAtPath: url.path)
        let profile = try #require(viewModel.sampleDatabaseProfile(at: url))
        let stored = try #require(viewModel.store)
        try await check(url, for: profile.id, in: stored)
        #expect(try stored.schemaChangeMarks(profileID: profile.id).count == 1)

        await viewModel.connect(profile: profile, dataDirectory: directory)
        await viewModel.harvestGraphNow()

        let marks = try await viewModel.timelineSnapshots()
        try #require(marks.count == 3)
        let end = try #require(SampleDatabase.seededHistoryEnd(of: marks))
        #expect(abs(end.timeIntervalSinceNow) < 120)
        #expect(marks.map { Int((end.timeIntervalSince($0.at) / 86_400).rounded()) } == [4, 18, 40])
        let newest = try await groups(of: marks[0], in: viewModel)
        #expect(newest.first { $0.id.name == "products" }?.rows == [
            SchemaChangeRow(kind: .changed, subject: .column("price"), attributes: [
                .init(name: .type, before: .text("INTEGER"), after: .text("REAL")),
            ]),
        ])
        #expect(newest.contains { $0.id.name == "newsletter_signups" && $0.change == .removed })

        // A history that holds a change of its own is never replaced.
        let session = try #require(viewModel.session)
        for try await _ in session.connection.execute("DROP TABLE reviews") {}
        await viewModel.harvestGraphNow()
        let dropped = try await entries(in: viewModel)
        #expect(dropped.count == 4, "\(dropped.joined(separator: "\n"))")
        viewModel.disconnect()
        await viewModel.closingGraphWork?.value
        await viewModel.connect(profile: profile, dataDirectory: directory)
        await viewModel.harvestGraphNow()
        let reopened = try await entries(in: viewModel)
        #expect(reopened.count == 4, "\(reopened.joined(separator: "\n"))")
        viewModel.disconnect()
    }

    // MARK: - Reset

    @Test func theLaterVersionIsResetToItsOwnSchema() async throws {
        defer { store.remove() }
        DriverRegistry.register(SQLiteDriver.self)
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let viewModel = try WorkspaceViewModel(storePath: store.path)
        await viewModel.openSampleDatabase(dataDirectory: directory)
        let later = try #require(viewModel.profiles.last)
        let url = SampleDatabase.fileURL(.later, in: directory)
        await viewModel.connect(profile: later, dataDirectory: directory)
        let session = try #require(viewModel.session)
        for try await _ in session.connection.execute("DROP TABLE reviews") {}

        await viewModel.beginSampleReset(of: later, dataDirectory: directory)?.value

        #expect(try rows("SELECT type FROM pragma_table_info('reviews') WHERE name = 'rating'", in: url) == [["REAL"]])
        #expect(try count("reviews", in: url) == 36)
        #expect(viewModel.activeProfileID == later.id)
        viewModel.disconnect()
    }

    /// A copy of the sample's connection opens the same file. The reset
    /// closes it whichever of the two is asked to reset, so no connection
    /// keeps writing to the file that was replaced.
    @Test func aSampleOpenUnderACopyOfItsConnectionIsClosedForTheReset() async throws {
        defer { store.remove() }
        DriverRegistry.register(SQLiteDriver.self)
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let viewModel = try WorkspaceViewModel(storePath: store.path)
        await viewModel.openSampleDatabase(dataDirectory: directory)
        let url = SampleDatabase.fileURL(in: directory)
        let original = try dump(url)
        let sample = try #require(viewModel.profiles.first)
        viewModel.duplicate(profile: sample)
        let copy = try #require(viewModel.profiles.first { $0.id != sample.id && $0.filePath == sample.filePath })
        await viewModel.connect(profile: copy, dataDirectory: directory)
        let open = try #require(viewModel.session)
        for try await _ in open.connection.execute("DELETE FROM reviews") {}
        let questions = Questions(answer: .discard)
        viewModel.askAboutUnsavedWork = questions.ask

        viewModel.confirmingSampleReset(of: sample, dataDirectory: directory, window: nil)
        await viewModel.sampleReset?.value

        #expect(questions.works.count == 1)
        #expect(try dump(url) == original)
        #expect(await !open.connection.ping())
        #expect(viewModel.activeProfileID == copy.id)
        #expect(viewModel.session != nil && viewModel.session?.id != open.id)
        #expect(viewModel.quickActionError == nil)
        #expect(viewModel.errorMessage == nil)
        viewModel.disconnect()
    }

    /// While another window is connected to the sample, a reset would take
    /// the file from under it. It is refused before anything is asked, with
    /// a sentence that names the connection of that window.
    @Test func aSampleOpenInAnotherWindowIsNotReset() async throws {
        defer { store.remove() }
        DriverRegistry.register(SQLiteDriver.self)
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try WorkspaceViewModel(storePath: store.path)
        await first.openSampleDatabase(dataDirectory: directory)
        let url = SampleDatabase.fileURL(in: directory)
        let session = try #require(first.session)
        for try await _ in session.connection.execute("DELETE FROM reviews") {}
        let second = try WorkspaceViewModel(storePath: store.path)
        let sample = try #require(second.profiles.first { $0.id == first.activeProfileID })
        let questions = Questions(answer: .discard)
        second.askAboutUnsavedWork = questions.ask

        second.confirmingSampleReset(of: sample, dataDirectory: directory, window: nil)
        await second.sampleReset?.value

        #expect(questions.works.isEmpty)
        #expect(second.quickActionError?.contains("“Sample Database”") == true)
        #expect(try count("reviews", in: url) == 0)
        #expect(first.session?.id == session.id)
        #expect(await session.connection.ping())
        first.disconnect()
    }

    /// A window that is still opening the sample has no session yet, and
    /// would have the old file open by the time the new one takes its name.
    @Test func aSampleBeingOpenedInAnotherWindowIsNotReset() async throws {
        defer { store.remove() }
        DriverRegistry.register(SQLiteDriver.self)
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try WorkspaceViewModel(storePath: store.path)
        await first.openSampleDatabase(dataDirectory: directory)
        let sample = try #require(first.profiles.first { $0.id == first.activeProfileID })
        first.disconnect()
        await first.closingGraphWork?.value
        let second = try WorkspaceViewModel(storePath: store.path)
        let questions = Questions(answer: .discard)
        first.askAboutUnsavedWork = questions.ask

        let opening = Task { await second.connect(profile: sample, dataDirectory: directory) }
        while !second.isConnecting, second.session == nil { await Task.yield() }
        first.confirmingSampleReset(of: sample, dataDirectory: directory, window: nil)
        let refusal = first.quickActionError
        await opening.value
        await first.sampleReset?.value

        #expect(questions.works.isEmpty)
        #expect(refusal?.contains("“Sample Database”") == true)
        second.disconnect()
    }

    /// A connect to the sample that starts while its file is being built
    /// again waits, and then opens the new file.
    @Test func aConnectWaitsForTheResetOfItsFile() async throws {
        defer { store.remove() }
        DriverRegistry.register(SQLiteDriver.self)
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try WorkspaceViewModel(storePath: store.path)
        await first.openSampleDatabase(dataDirectory: directory)
        let url = SampleDatabase.fileURL(in: directory)
        let sample = try #require(first.profiles.first { $0.id == first.activeProfileID })
        let session = try #require(first.session)
        for try await _ in session.connection.execute("DELETE FROM reviews") {}
        first.disconnect()
        await first.closingGraphWork?.value
        let second = try WorkspaceViewModel(storePath: store.path)

        let reset = try #require(first.beginSampleReset(of: sample, dataDirectory: directory))
        await second.connect(profile: sample, dataDirectory: directory)
        var counts: [BerryValue] = []
        for try await event in try #require(second.session).connection.execute("SELECT count(*) FROM reviews") {
            if case .rows(let rows) = event { counts += rows.map { $0[0] } }
        }
        await reset.value

        #expect(counts == [.int(36)])
        #expect(try count("reviews", in: url) == 36)
        second.disconnect()
    }

    @Test func resetRestoresTheSampleAndTouchesNothingElse() async throws {
        defer { store.remove() }
        DriverRegistry.register(SQLiteDriver.self)
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let viewModel = try WorkspaceViewModel(storePath: store.path)
        let other = directory.appendingPathComponent("mine.sqlite")
        try SampleDatabase.ensureFile(at: other, script: "CREATE TABLE mine (id INTEGER PRIMARY KEY); INSERT INTO mine VALUES (7);")
        let otherContent = try Data(contentsOf: other)
        let mine = ConnectionProfile(driverID: "sqlite", name: "Mine", filePath: other.path)
        viewModel.save(profile: mine, secrets: .init())

        await viewModel.openSampleDatabase(dataDirectory: directory)
        let url = SampleDatabase.fileURL(in: directory)
        let laterContent = try Data(contentsOf: SampleDatabase.fileURL(.later, in: directory))
        let original = try dump(url)
        let profile = try #require(viewModel.profiles.first { $0.name == L("Sample Database") })
        let session = try #require(viewModel.session)
        for try await _ in session.connection.execute("DROP TABLE reviews") {}
        for try await _ in session.connection.execute("DELETE FROM shipment_items") {}
        await viewModel.harvestGraphNow()
        #expect(try await viewModel.timelineSnapshots().count == 4)

        // A connection that is not a sample is never reset.
        #expect(viewModel.beginSampleReset(of: mine, dataDirectory: directory) == nil)
        #expect(try Data(contentsOf: other) == otherContent)
        #expect(throws: SampleDatabase.BuildError.self) { try count("reviews", in: url) }

        await viewModel.beginSampleReset(of: profile, dataDirectory: directory)?.value

        #expect(viewModel.errorMessage == nil)
        #expect(try dump(url) == original)
        #expect(try Data(contentsOf: other) == otherContent)
        #expect(try Data(contentsOf: SampleDatabase.fileURL(.later, in: directory)) == laterContent)
        #expect(viewModel.profiles.map(\.id).contains(profile.id))
        #expect(viewModel.profiles.count == 3)
        // The sample was the open connection, so it is open again, with the
        // history it came with and nothing of the changes that are gone.
        #expect(viewModel.activeProfileID == profile.id)
        #expect(viewModel.objects.contains { $0.name == "reviews" })
        await viewModel.harvestGraphNow()
        #expect(try await viewModel.timelineSnapshots().count == 3)
        viewModel.disconnect()
    }

    @Test func resetAsksFirstAndCanBeCancelled() async throws {
        defer { store.remove() }
        DriverRegistry.register(SQLiteDriver.self)
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let viewModel = try WorkspaceViewModel(storePath: store.path)
        await viewModel.openSampleDatabase(dataDirectory: directory)
        let profile = try #require(viewModel.profiles.first)
        let questions = Questions(answer: .cancel)
        viewModel.askAboutUnsavedWork = questions.ask
        let session = try #require(viewModel.session)
        for try await _ in session.connection.execute("DELETE FROM reviews") {}

        viewModel.confirmingSampleReset(of: profile, dataDirectory: directory, window: nil)

        let asked = questions.works
        try #require(asked.count == 1)
        guard case .resettingSample(let name) = asked[0].step else {
            Issue.record("the question is about the reset")
            return
        }
        #expect(name == profile.name)
        let alert = UnsavedWorkAlert.make(for: asked[0], bundle: berryModuleBundle)
        #expect(alert.messageText == "Reset the sample “Sample Database”?")
        #expect(alert.informativeText.contains("No other connection or file is touched."))
        #expect(alert.buttons.map(\.title) == ["Reset Sample", "Cancel"])
        #expect(viewModel.session?.id == session.id)
        #expect(try count("reviews", in: SampleDatabase.fileURL(in: directory)) == 0)
        viewModel.disconnect()
    }

    /// A sample that is not the open connection is reset through the same
    /// question, and the connection that is open stays as it is.
    @Test func aConfirmedResetOfAClosedSampleKeepsTheOpenConnection() async throws {
        defer { store.remove() }
        DriverRegistry.register(SQLiteDriver.self)
        let directory = try makeDataDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let viewModel = try WorkspaceViewModel(storePath: store.path)
        await viewModel.openSampleDatabase(dataDirectory: directory)
        let url = SampleDatabase.fileURL(in: directory)
        let original = try dump(url)
        let sample = try #require(viewModel.profiles.first)
        let sampleSession = try #require(viewModel.session)
        for try await _ in sampleSession.connection.execute("DELETE FROM reviews") {}
        #expect(try count("reviews", in: url) == 0)

        let other = directory.appendingPathComponent("mine.sqlite")
        try SampleDatabase.ensureFile(at: other, script: "CREATE TABLE mine (id INTEGER PRIMARY KEY);")
        let mine = ConnectionProfile(driverID: "sqlite", name: "Mine", filePath: other.path)
        viewModel.save(profile: mine, secrets: .init())
        await viewModel.connect(profile: mine)
        let open = try #require(viewModel.session)
        #expect(viewModel.activeProfileID == mine.id)
        let questions = Questions(answer: .discard)
        viewModel.askAboutUnsavedWork = questions.ask

        // The view puts a progress view in place of the open connection's
        // tabs while `isConnecting` is set.
        let watch = Task { @MainActor in
            var wasConnecting = false
            while !Task.isCancelled {
                wasConnecting = wasConnecting || viewModel.isConnecting
                await Task.yield()
            }
            return wasConnecting
        }
        viewModel.confirmingSampleReset(of: sample, dataDirectory: directory, window: nil)
        #expect(viewModel.isResettingSample)
        await viewModel.sampleReset?.value
        watch.cancel()

        #expect(await watch.value == false)
        #expect(viewModel.isResettingSample == false)
        #expect(viewModel.quickActionError == nil)
        #expect(questions.works.count == 1)
        #expect(questions.works.first?.items.isEmpty == true)
        #expect(viewModel.errorMessage == nil)
        #expect(try dump(url) == original)
        #expect(viewModel.session?.id == open.id)
        #expect(viewModel.activeProfileID == mine.id)
        #expect(viewModel.objects.map(\.name) == ["mine"])
        viewModel.disconnect()
    }
}
