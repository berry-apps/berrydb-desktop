import BerryCredentials
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import BerryGraph
import BerryStore
import Foundation
import Testing

@testable import BerryCore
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

    /// A key on two columns is one change, also once its rules are read.
    @Test func aKeyOfTwoColumnsIsOneChange() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let profile = makeProfile()
        try await visit(vm, profile, running: """
            CREATE TABLE customers (shop INTEGER, id INTEGER, PRIMARY KEY (shop, id));
            CREATE TABLE orders (id INTEGER PRIMARY KEY, shop INTEGER, buyer INTEGER);
            """)
        try await waitForRules(vm, after: 0)
        vm.disconnect()

        let other = try WorkspaceViewModel(storePath: tempPath("other"))
        await other.connect(profile: ConnectionProfile(driverID: "sqlite", name: "other", filePath: profile.filePath))
        try await exec("""
            DROP TABLE orders;
            CREATE TABLE orders (id INTEGER PRIMARY KEY, shop INTEGER, buyer INTEGER, FOREIGN KEY (shop, buyer) REFERENCES customers (shop, id));
            """, on: try #require(other.session))
        other.disconnect()

        let reads = vm.rulesRevision
        try await visit(vm, profile)
        try await waitForRules(vm, after: reads)
        let mark = try #require(try await vm.timelineSnapshots().first)
        #expect(mark.itemCount == 1 && mark.relationsAdded == 1 && mark.rulesChanged == 0)
        // The key is listed, with its rules.
        let entries = try await vm.timelineEntries(of: try #require(mark.id), from: nil).entries
        #expect(entries.map(\.kind) == [.relationAdded, .relationAdded, .rulesChanged])
        let note = SchemaCheckNote.changed(count: mark.itemCount, since: mark.at, firstChangeID: 1)
        #expect(note.text.hasPrefix("1 schema change since "))
        vm.disconnect()
    }

    /// They are read after the check, which found nothing new by then.
    @Test func aChangeOfRoutinesAloneIsNotZeroChanges() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let profile = makeProfile()
        // Routines are kept for a saved connection alone.
        vm.save(profile: profile, secrets: ConnectionSecrets())
        try await visit(vm, profile, running: "CREATE TABLE customers (id INTEGER PRIMARY KEY)")
        let store = try #require(vm.store), id = profile.id
        // The first list is what is there, and records no change.
        try await until { (try? store.schemaGraphState(profileID: id)?.routinesCheckedAt) != nil }
        await vm.untilRoutinesAreRead()
        let lastVisit = try lastCheck(vm, profile)
        vm.disconnect()

        try await visit(vm, profile)
        try await exec("""
            CREATE TRIGGER log_insert AFTER INSERT ON customers BEGIN SELECT 1; END;
            CREATE TRIGGER log_delete AFTER DELETE ON customers BEGIN SELECT 1; END;
            """, on: try #require(vm.session))
        try await vm.refreshObjects(harvestReason: .ownDDL)
        try await until {
            if case .changed? = await vm.schemaCheck { true } else { false }
        }

        let mark = try #require(try await vm.timelineSnapshots().first)
        #expect(mark.itemCount == 0 && mark.routineCount == 2)
        let changeID = try #require(mark.id)
        #expect(vm.schemaCheck == .changed(count: 2, since: lastVisit, firstChangeID: changeID))
        vm.disconnect()
    }

    @Test func aChangeOfRoutinesBySomebodyElseIsCountedAtTheNextVisit() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let profile = makeProfile()
        vm.save(profile: profile, secrets: ConnectionSecrets())
        try await visit(vm, profile, running: "CREATE TABLE customers (id INTEGER PRIMARY KEY)")
        await vm.untilRoutinesAreRead()
        let store = try #require(vm.store), lastVisit = try lastCheck(vm, profile)
        vm.disconnect()

        let other = try await SQLiteDriver().connect(ConnectionConfig(driver: .sqlite, name: "other", filePath: profile.filePath))
        for try await _ in other.execute("CREATE TRIGGER log_insert AFTER INSERT ON customers BEGIN SELECT 1; END;") {}
        await other.close()
        // More than the hour goes by for which a list counts as read.
        let readAt = try #require(try store.schemaGraphState(profileID: profile.id)?.routinesCheckedAt)
        try store.updateSchemaGraphState(profileID: profile.id) { $0.routinesCheckedAt = readAt.addingTimeInterval(-7_200) }

        try await visit(vm, profile)
        await vm.untilRoutinesAreRead()
        let mark = try #require(try await vm.timelineSnapshots().first)
        #expect(mark.itemCount == 0 && mark.routineCount == 1)
        let changeID = try #require(mark.id)
        #expect(vm.schemaCheck == .changed(count: 1, since: lastVisit, firstChangeID: changeID))
        #expect(!vm.isSchemaCheckWithoutRoutines)
        vm.disconnect()
    }

    /// Within the hour, and without a second connection, the tables are read
    /// alone. "No schema changes" would then stand for routines that nobody
    /// looked at.
    @Test func aCheckWithoutTheRoutinesSaysSo() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let profile = makeProfile()
        vm.save(profile: profile, secrets: ConnectionSecrets())
        try await visit(vm, profile, running: "CREATE TABLE customers (id INTEGER PRIMARY KEY)")
        await vm.refreshSchemaAndWait()
        await vm.untilRoutinesAreRead()
        #expect(vm.schemaCheck == .recorded && !vm.isSchemaCheckWithoutRoutines)
        let lastVisit = try lastCheck(vm, profile)
        vm.disconnect()
        #expect(!vm.isSchemaCheckWithoutRoutines)

        try await visit(vm, profile)
        await vm.untilRoutinesAreRead()
        #expect(vm.schemaCheck == .unchanged(since: lastVisit) && vm.isSchemaCheckWithoutRoutines)

        await vm.refreshSchemaAndWait()
        await vm.untilRoutinesAreRead()
        #expect(vm.schemaCheck == .unchanged(since: lastVisit) && !vm.isSchemaCheckWithoutRoutines)

        vm.routineConnections = MetadataConnections(isReadOnly: true, driverType: { _ in nil })
        try await exec("CREATE TABLE orders (id INTEGER PRIMARY KEY)", on: try #require(vm.session))
        await vm.refreshSchemaAndWait(harvestReason: .ownDDL)
        await vm.untilRoutinesAreRead()
        #expect(vm.routineOutcome == .noConnection && vm.isSchemaCheckWithoutRoutines)
        guard case .changed(count: 1, since: lastVisit, firstChangeID: _)? = vm.schemaCheck else {
            Issue.record("the new table is counted: \(String(describing: vm.schemaCheck))")
            return
        }
        vm.disconnect()
    }

    @Test func theTextNamesWhatWasChecked() {
        let day = Date(timeIntervalSince1970: 1_797_000_000), added = ". Only tables and views were checked."
        for note in [SchemaCheckNote.changed(count: 2, since: day, firstChangeID: 1), .unchanged(since: day), .recorded] {
            #expect(note.text(isWithoutRoutines: true) == note.text + added)
            #expect(note.text(isWithoutRoutines: false) == note.text)
        }
        // It says already that nothing was checked.
        let notChecked = SchemaCheckNote.notChecked(.production)
        #expect(notChecked.text(isWithoutRoutines: true) == notChecked.text)
    }

    private func waitForRules(_ vm: WorkspaceViewModel, after reads: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(240)
        while vm.rulesRevision <= reads {
            guard ContinuousClock.now < deadline else {
                Issue.record("the rules were not read")
                return
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test func aCheckThatFailedSaysNotCheckedWithTheCause() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let profile = makeProfile()
        try await visit(vm, profile, running: "CREATE TABLE customers (id INTEGER PRIMARY KEY)")
        let session = try #require(vm.session)

        // The connection the passes read through dies; the next pass fails.
        let dead = try await vm.metadataConnections.connection(for: session)
        await dead.close()
        // No digest is made after one that did not complete.
        let isComplete = await vm.harvestGraph(reason: .userAction)
        #expect(!isComplete)

        guard case let .notChecked(.failed(code))? = vm.schemaCheck else {
            Issue.record("a failed pass must not read as a schema without changes: \(String(describing: vm.schemaCheck))")
            return
        }
        #expect(code != nil)
        #expect(vm.schemaCheck?.text.hasPrefix("Schema changes not checked: ") == true)
        vm.disconnect()
    }

    /// The rules are read after a pass has said what it found, and its changes
    /// are counted again then. The next pass can fail meanwhile.
    @Test func countingAgainDoesNotHideAPassThatFailed() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        let profile = makeProfile()
        try await visit(vm, profile, running: "CREATE TABLE customers (id INTEGER PRIMARY KEY)")
        let session = try #require(vm.session)
        #expect(vm.schemaCheck == .recorded)
        let dead = try await vm.metadataConnections.connection(for: session)
        await dead.close()

        let counting = Task {
            while !Task.isCancelled { await vm.recountSchemaChanges(of: session, profileID: profile.id) }
        }
        let isComplete = await vm.harvestGraph(reason: .userAction)
        counting.cancel()
        await counting.value
        #expect(!isComplete)
        guard case .notChecked(.failed)? = vm.schemaCheck else {
            Issue.record("\(String(describing: vm.schemaCheck))")
            return
        }
        vm.disconnect()
    }

    @Test func aProductionConnectionSaysWhyItIsNotChecked() async throws {
        let vm = try WorkspaceViewModel(storePath: tempPath("store"))
        await vm.connect(profile: makeProfile(envColor: "production"))
        await vm.harvestGraphNow()

        #expect(vm.schemaCheck == .notChecked(.production))
        #expect(vm.schemaStatus.situation == .production)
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
            "%@. Only tables and views were checked.", "Schema recorded for the first time", "Schema changes not checked: %@",
            "a production connection is not read in the background",
            "the connection to the database was lost or could not be opened", "this account may not read the schema of the database",
            "reading the schema took too long",
            "the check was stopped", "the result could not be saved", "the database did not answer a read of its schema",
            "the last check did not finish", "Show these changes in Schema History",
        ] {
            let missing = "\u{0}missing"
            #expect(bundle.localizedString(forKey: key, value: missing, table: nil) != missing, "\(language).lproj has no entry for \(key)")
        }
    }
}
