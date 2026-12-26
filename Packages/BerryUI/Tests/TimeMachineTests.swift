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

    /// Asks for a pass twice, as a refresh and a person can, and waits until
    /// the rules are read, which comes after the outcome of a pass.
    private func harvest(_ vm: WorkspaceViewModel, _ profile: ConnectionProfile) async throws {
        try await vm.refreshObjects()
        await vm.harvestGraphNow()
        let store = try #require(vm.store)
        let deadline = ContinuousClock.now + .seconds(150)
        while true {
            let state = try store.schemaGraphState(profileID: profile.id)
            if let read = state?.rulesCheckedAt, read == state?.lastCheckedAt { return }
            guard ContinuousClock.now < deadline else {
                Issue.record("the rules were not read")
                return
            }
            try await Task.sleep(for: .milliseconds(2))
        }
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
        try await harvest(vm, profile)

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
        try await harvest(vm, profile)

        let marks = try await vm.timelineSnapshots()
        // One mark per change of the schema, its rules included, whichever
        // pass read them. The pass over the empty schema at connect changes
        // nothing.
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
        // The rules give the whole key in the place of its column pair.
        #expect(groups[2].rows.map(\.kind) == [.added])
        #expect(groups[2].rows.map(\.subject) == [.foreignKey("(customer_id) → customer (id)")])

        // The first mark holds what the first pass found, and nothing of the
        // second.
        let first = try await vm.timelineEntries(of: try #require(marks[1].id), from: nil)
        #expect(first.entries.map(\.name) == ["customer", "import_run"])
        #expect(first.entries.allSatisfy { $0.kind == .added })

        // From the table in the object list, its own changes only.
        let table = try #require(vm.objects.first { $0.name == "import_run" })
        vm.openSchemaHistory(of: table)
        let object = try #require(vm.timelineObject)
        #expect(vm.activeTab?.id == "tool:timeline")
        #expect(object == groups[2].id)
        #expect(try await vm.timelineSnapshots(of: object).map(\.id) == marks.map(\.id))
        let own = try await vm.timelineEntries(of: try #require(marks[0].id), only: object, from: nil)
        #expect(own.entries.map(\.kind) == [.relationAdded, .rulesChanged])
        #expect(try await vm.recordedObjects().map(\.name) == ["customer", "customer_names", "import_run"])
        // The line above the object list counted the changes of all tables.
        vm.openSchemaHistory(at: try #require(marks[1].id))
        #expect(vm.timelineObject == nil)
        // The button goes back to the tab as it was; a new tab starts whole.
        vm.openSchemaHistory(of: table)
        vm.openTool(.timeline)
        #expect(vm.timelineObject == object)
        vm.closeTab(id: "tool:timeline")
        vm.openTool(.timeline)
        #expect(vm.timelineObject == nil)
        vm.openSchemaHistory(of: table)

        #expect(vm.listedObject(groups[0].id)?.name == "customer")
        #expect(vm.listedObject(groups[1].id)?.kind == .view)
        vm.disconnect()
        #expect(vm.timelineObject == nil)
    }

    @Test func noSnapshotsWithoutHarvest() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        #expect(try await vm.timelineSnapshots().isEmpty)
        #expect(try await vm.timelineEntries(of: 1, from: nil).entries.isEmpty)
        #expect(try await vm.recordedObjects().isEmpty)
    }
}
