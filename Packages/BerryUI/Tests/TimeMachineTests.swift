import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import BerryGraph
import BerryStore
import Foundation
import Testing

@testable import BerryUI

/// Time Machine Timeline — end-to-end through the
/// workspace against an in-process SQLite schema. Serialized: registers
/// `SQLiteDriver` (shared global `DriverRegistry` state), same caveat
/// `WorkspaceGraphTests` documents.
@MainActor
@Suite("Time Machine (WorkspaceViewModel)", .serialized)
struct TimeMachineTests {
    private func tempPath(_ tag: String) -> String {
        NSTemporaryDirectory() + "berry-\(tag)-\(UUID().uuidString).sqlite"
    }

    private func exec(_ sql: String, on session: Session) async throws {
        for try await _ in session.connection.execute(sql) {}
    }

    private func makeSQLiteDB() -> String {
        DriverRegistry.register(SQLiteDriver.self)
        let path = tempPath("db")
        FileManager.default.createFile(atPath: path, contents: nil)
        return path
    }

    /// SQLite changes a type, a key or the column order by building the
    /// table again, which is what the second pass sees here.
    @Test func aRecordedChangeShowsWhatChangedBeforeAndAfter() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let profile = ConnectionProfile(driverID: "sqlite", name: "twin", filePath: makeSQLiteDB())
        await vm.connect(profile: profile)
        let session = try #require(vm.session)

        try await exec("""
            BEGIN;
            CREATE TABLE customer (id INTEGER PRIMARY KEY, code VARCHAR(64) NOT NULL DEFAULT 'x', name TEXT);
            CREATE INDEX customer_code ON customer (code);
            CREATE TABLE import_run (id INTEGER PRIMARY KEY, customer_id INTEGER);
            COMMIT;
            """, on: session)
        try await vm.refreshObjects()
        await vm.harvestGraphNow()

        try await exec("""
            BEGIN;
            DROP TABLE customer;
            CREATE TABLE customer (id INTEGER PRIMARY KEY, name TEXT, code VARCHAR(32) DEFAULT 'x');
            CREATE UNIQUE INDEX customer_code ON customer (code, name);
            DROP TABLE import_run;
            CREATE TABLE import_run (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customer (id));
            CREATE VIEW customer_names AS SELECT name FROM customer;
            COMMIT;
            """, on: session)
        try await vm.refreshObjects()
        await vm.harvestGraphNow()

        let marks = try await vm.timelineSnapshots()
        // One mark per pass that changed the schema. The pass over the empty
        // schema at connect changes nothing.
        try #require(marks.count == 2)
        #expect((marks[0].added, marks[0].changed, marks[0].relationsAdded) == (1, 1, 1))

        let page = try await vm.timelineEntries(of: try #require(marks[0].id), from: nil)
        #expect(page.next == nil)
        var changes = SchemaChangeGroups()
        changes.append(page.entries)
        let groups = changes.groups
        #expect(groups.map(\.id.name) == ["customer", "customer_names", "import_run"])
        try #require(groups.count == 3)

        #expect(groups[0].change == .changed)
        #expect(groups[0].rows == [
            SchemaChangeRow(kind: .changed, subject: .column("code"), attributes: [
                .init(name: .type, before: .text("VARCHAR(64)"), after: .text("VARCHAR(32)")),
                .init(name: .nullable, before: .flag(false), after: .flag(true)),
            ]),
            SchemaChangeRow(kind: .changed, subject: .columnOrder),
            SchemaChangeRow(kind: .changed, subject: .index("customer_code"), attributes: [
                .init(name: .columns, before: .text("code"), after: .text("code, name")),
                .init(name: .unique, before: .flag(false), after: .flag(true)),
            ]),
        ])
        #expect(SchemaChangeText.caption(of: groups[1]) == L("View added"))
        #expect(groups[2].change == nil)
        #expect(groups[2].rows == [SchemaChangeRow(kind: .added, subject: .foreignKey("customer_id → customer.id"))])

        // The first mark holds what the first pass found, and nothing of the
        // second.
        let first = try await vm.timelineEntries(of: try #require(marks[1].id), from: nil)
        #expect(first.entries.map(\.name) == ["customer", "import_run"])
        #expect(first.entries.allSatisfy { $0.kind == .added })

        #expect(vm.listedObject(groups[0].id)?.name == "customer")
        #expect(vm.listedObject(groups[1].id)?.kind == .view)
        vm.disconnect()
    }

    @Test func noSnapshotsWithoutHarvest() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        #expect(try await vm.timelineSnapshots().isEmpty)
        #expect(try await vm.timelineEntries(of: 1, from: nil).entries.isEmpty)
    }
}
