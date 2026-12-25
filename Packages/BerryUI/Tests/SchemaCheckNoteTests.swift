import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import BerryGraph
import BerryStore
import Foundation
import Testing

@testable import BerryUI

/// The line above the object list: what the schema check of a session found
/// since the last check of an earlier one. Serialized: it registers
/// `SQLiteDriver` in the shared `DriverRegistry`.
@MainActor
@Suite("Schema check line", .serialized)
struct SchemaCheckNoteTests {
    private func tempPath(_ tag: String) -> String {
        NSTemporaryDirectory() + "berry-\(tag)-\(UUID().uuidString).sqlite"
    }

    private func exec(_ sql: String, on session: Session) async throws {
        for try await _ in session.connection.execute(sql) {}
    }

    private func makeProfile(envColor: String? = nil) -> ConnectionProfile {
        DriverRegistry.register(SQLiteDriver.self)
        let path = tempPath("db")
        FileManager.default.createFile(atPath: path, contents: nil)
        return ConnectionProfile(driverID: "sqlite", name: "shop", envColor: envColor, filePath: path)
    }

    /// Connects, which starts a pass of its own, and waits for a pass asked
    /// for here: the line is then about a completed check.
    private func visit(_ vm: WorkspaceViewModel, _ profile: ConnectionProfile, running sql: String? = nil) async throws {
        await vm.connect(profile: profile)
        let session = try #require(vm.session)
        if let sql { try await exec(sql, on: session) }
        await vm.harvestGraphNow()
    }

    private func lastCheck(_ vm: WorkspaceViewModel, _ profile: ConnectionProfile) throws -> Date {
        let store = try #require(vm.store)
        return try #require(try GraphReader(store: store).state(profileID: profile.id).checkedAt)
    }

    @Test func changesSinceTheLastVisitAreCountedAndOpenTheHistoryThere() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let profile = makeProfile()

        try await visit(vm, profile, running: "CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT)")
        guard case .recorded? = vm.schemaCheck else {
            Issue.record("the first check has nothing to compare with: \(String(describing: vm.schemaCheck))")
            return
        }
        let lastVisit = try lastCheck(vm, profile)
        vm.disconnect()
        #expect(vm.schemaCheck == nil)

        // Somebody else changes the database between the two visits.
        let other = try WorkspaceViewModel(storePath: tempPath("other"))
        await other.connect(profile: ConnectionProfile(driverID: "sqlite", name: "other", filePath: profile.filePath))
        let otherSession = try #require(other.session)
        try await exec("""
            BEGIN;
            ALTER TABLE customers ADD COLUMN email TEXT;
            CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers (id));
            COMMIT;
            """, on: otherSession)
        other.disconnect()

        try await visit(vm, profile)
        let marks = try await vm.timelineSnapshots()
        try #require(marks.count == 2)
        let newest = try #require(marks[0].id)
        // A changed table, an added table and its foreign key.
        #expect(vm.schemaCheck == .changed(count: 3, since: lastVisit, firstChangeID: newest))
        #expect(vm.schemaCheck?.text.hasPrefix("3 schema changes since ") == true)

        vm.openSchemaHistory(at: newest)
        #expect(vm.timelineStart?.changeID == newest)
        #expect(vm.activeTab?.id == "tool:timeline")
        // Asked for again, the same change opens again.
        let opened = vm.timelineStart
        vm.openSchemaHistory(at: newest)
        #expect(vm.timelineStart != opened)
        // Opened from the toolbar afterwards, the history starts at its
        // newest change, not at the one the line once pointed to.
        vm.openTool(.timeline)
        #expect(vm.timelineStart == nil)
        vm.disconnect()

        // Nothing changed before the third visit: the line gives the date of
        // the check before it.
        let thirdVisit = Date()
        try await visit(vm, profile)
        guard case .unchanged(let since)? = vm.schemaCheck else {
            Issue.record("nothing changed since the second visit: \(String(describing: vm.schemaCheck))")
            return
        }
        // The time is the one of the check it compares with, made in the
        // second visit, not the one of the check that just ran.
        #expect(since > lastVisit && since < thirdVisit)
        #expect(vm.schemaCheck?.text == "No schema changes since the last check on " + since.formatted(date: .abbreviated, time: .shortened))
        vm.disconnect()
    }

    @Test func aCheckThatFailedSaysNotCheckedWithTheCause() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let profile = makeProfile()
        try await visit(vm, profile, running: "CREATE TABLE customers (id INTEGER PRIMARY KEY)")
        let session = try #require(vm.session)

        // The connection the passes read through dies; the next pass fails.
        let dead = try await vm.metadataConnections.connection(for: session)
        await dead.close()
        await vm.harvestGraphNow()

        guard case let .notChecked(.failed(code))? = vm.schemaCheck else {
            Issue.record("a failed pass must not read as a schema without changes: \(String(describing: vm.schemaCheck))")
            return
        }
        #expect(code != nil)
        #expect(vm.schemaCheck?.text.hasPrefix("Schema changes not checked: ") == true)
        vm.disconnect()
    }

    @Test func aProductionConnectionSaysWhyItIsNotChecked() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        await vm.connect(profile: makeProfile(envColor: "production"))
        await vm.harvestGraphNow()

        #expect(vm.schemaCheck == .notChecked(.production))
        #expect(vm.timelineEmptyText == "A production connection is not read in the background, so no schema changes are recorded for it.")
        vm.disconnect()
    }

    /// In English a missing entry reads the same as a present one, so every
    /// key is looked up in both files.
    @Test(arguments: ["en", "vi"])
    func everyTextHasAnEntry(language: String) throws {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        let bundle = try #require(Bundle(path: path))
        for key in [
            "%lld schema changes since %@", "1 schema change since %@", "No schema changes since the last check on %@",
            "A production connection is not read in the background, so no schema changes are recorded for it.",
            "Schema changes are recorded for saved connections only.",
            "Schema recorded for the first time. Checked %@", "Schema changes not checked: %@",
            "a production connection is not read in the background",
            "the connection for reading the schema could not be opened", "reading the schema took too long",
            "the check was stopped", "the result could not be saved", "the database did not answer a read of its schema",
            "the last check did not finish", "Show these changes in Time Machine",
        ] {
            let missing = "\u{0}missing"
            #expect(bundle.localizedString(forKey: key, value: missing, table: nil) != missing, "\(language).lproj has no entry for \(key)")
        }
    }
}
