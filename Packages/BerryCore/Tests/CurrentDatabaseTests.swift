import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Statements written for objects of one database on a connection that a
/// `USE` moved to another.
@Suite("Statements bound to a database")
struct CurrentDatabaseTests {
    private struct Approve: WritePrompter {
        func present(_ prompt: WritePrompt) async -> WritePromptAnswer { .approved(typed: prompt.expectedTypedName) }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    private final class Snapshots: SchemaSnapshotSink, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [[String]] = []
        func recordSnapshot(profileID _: UUID?, objects: [SchemaObject]) {
            lock.withLock { recorded.append(objects.map(\.name).sorted()) }
        }
        var names: [[String]] { lock.withLock { recorded } }
    }

    private let connection = SwitchingConnection(["a": ["t", "only_a"], "b": ["t", "only_b"]], current: "a")

    private func makeSession(isProduction: Bool = false) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: isProduction,
            config: ConnectionConfig(driver: .sqlserver, name: "switching", database: "a"),
            connection: connection, capabilities: SQLServerDriver.capabilities, dialect: SQLServerDriver.dialect,
            driverDisplayName: "Switching", tunnel: nil, recordHistory: false
        )
    }

    private static let listed = SchemaObject(kind: .table, name: "t", database: "dbo", catalog: "a")

    private static func isRefusal(_ error: (any Error)?) -> Bool {
        guard case .databaseChanged(expected: "a", current: "b")? = error as? DriverError else { return false }
        return true
    }

    /// What ran in the other database besides the transaction around it.
    private func ranElsewhere() async -> [String] {
        await connection.sent.filter { $0.database == "b" }.map(\.sql).filter {
            !$0.hasPrefix("BEGIN") && !$0.hasPrefix("ROLLBACK") && !$0.contains("XACT_STATE")
        }
    }

    private func expectRefused(_ body: (Session) async throws -> Void) async {
        await connection.use("b")
        let session = makeSession()
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        await #expect { try await body(session) } throws: { Self.isRefusal($0) }
        #expect(await ranElsewhere() == [])
        #expect(await connection.serverTransactionState() == .none)
    }

    @Test func gridEditsAreRefused() async {
        await expectRefused { session in
            var edits = ChangeSet(table: Self.listed.ref, pkColumns: ["id"])
            edits.stageDelete(pk: ["id": .int(1)])
            try await edits.apply(on: session)
        }
    }

    /// Both databases have the table without a comment, so nothing else tells
    /// that the review was about the other one.
    @Test(arguments: ["a", nil]) func aReviewedCommentIsRefused(catalog: String?) async throws {
        let columns = ["place", "kind", "is_there", "may_comment", "in_memory", "is_text", "has_comment", "comment"]
        await connection.answer("AS may_comment", columns: columns, rows: [
            [.int(0), .text("t"), .int(1), .int(1), .int(0), .int(1), .int(0), .null],
        ])
        let session = makeSession()
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let edit = CommentEdit(object: TableRef(database: "dbo", name: "t", catalog: catalog), kind: .table, new: "New")
        let plan = try await CommentPlan.read([edit], on: session)
        #expect(plan.database == "a" && plan.statements.count == 1)

        await connection.use("b")
        await #expect { _ = try await plan.run(on: session) } throws: { Self.isRefusal($0) }
        #expect(await ranElsewhere() == [])
        #expect(await connection.serverTransactionState() == .none)
    }

    @Test func aTableIsNotRead() async {
        await expectRefused { session in
            for try await _ in QueryService.selectAll(table: Self.listed.ref, on: session) {}
        }
    }

    @Test func aNewTableIsNotCreated() async {
        await expectRefused { session in
            let design = TableDesign(name: "n", columns: [ColumnDesign(name: "id", type: "INT")], catalog: "a")
            try await design.apply(on: session)
        }
    }

    @Test func anAlterationIsRefused() async {
        await expectRefused { session in
            let original = TableDesign(
                name: "t", database: "dbo", columns: [ColumnDesign(name: "id", type: "int")], catalog: "a"
            )
            var edited = original
            edited.columns.append(ColumnDesign(name: "added", type: "INT"))
            try await TableAlteration(original: original, edited: edited, driver: .sqlserver).apply(on: session)
        }
    }

    @Test func anImportIsRefusedWithoutNamingALine() async {
        await expectRefused { session in
            _ = try await CSVImporter.import(
                records: CSVParser.parse("1\n2", delimiter: ","), into: Self.listed.ref,
                mapping: [CSVImporter.ColumnMapping(csvIndex: 0, tableColumn: "id")], on: session, presenter: Approve()
            )
        }
    }

    /// The refusal comes before the file is written, so an earlier backup of
    /// that name is still there.
    @Test func aBackupIsRefused() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-\(UUID().uuidString).sql")
        try "earlier backup".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        await expectRefused { session in
            try await BackupService.backupSQL(session: session, objects: [Self.listed], to: file)
        }
        #expect(try String(contentsOf: file, encoding: .utf8) == "earlier backup")
    }

    /// The refusal comes after BEGIN, whose transaction still has to end.
    @Test func dropsLeaveNoTransactionOpen() async {
        await expectRefused { session in
            try await TransactionScope.runApprovedDrops(
                ["DROP TABLE t;", "DROP TABLE only_a;"], on: session.requiring(database: "a")
            )
        }
        #expect(await connection.sent.contains(.init("b", "ROLLBACK TRANSACTION")))
    }

    @Test func aMatchingDatabaseRunsTheStatement() async throws {
        let session = makeSession()
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        var edits = ChangeSet(table: Self.listed.ref, pkColumns: ["id"])
        edits.stageDelete(pk: ["id": .int(1)])
        try await edits.apply(on: session)
        #expect(await connection.sent.contains { $0.database == "a" && $0.sql.hasPrefix("DELETE FROM [dbo].[t]") })
    }

    /// Statements the user writes go wherever the connection is.
    @Test func anUnboundSessionIsNotRefused() async throws {
        await connection.use("b")
        for try await _ in QueryService.execute("SELECT 1", on: makeSession()) {}
        #expect(await ranElsewhere().count == 1)
    }

    @Test func aRefusalIsReportedOnce() async throws {
        await connection.use("b")
        let refusals = Counter()
        var session = makeSession()
        session.onDatabaseChanged = { refusals.add() }
        do {
            for try await _ in QueryService.selectAll(table: Self.listed.ref, on: session) {}
        } catch {}
        #expect(refusals.value == 1)
        _ = try? await SchemaCatalog(session: session).tableDetail(Self.listed.ref)
        #expect(refusals.value == 2)
    }

    /// A typed confirmation on production asks for the name of the database
    /// the statements are bound to.
    @Test func theConfirmationNamesTheBoundDatabase() {
        #expect(WriteTarget(session: makeSession()).databaseName == "a")
        #expect(WriteTarget(session: makeSession().requiring(database: "b")).databaseName == "b")
    }

    // MARK: The object list

    @Test func theListKnowsItsDatabase() async throws {
        let catalog = SchemaCatalog(session: makeSession())
        #expect(await !catalog.hasMoved())
        #expect(try await catalog.objects().contains(Self.listed))
        #expect(await catalog.listedDatabase == "a")
        #expect(await !catalog.hasMoved())

        await connection.use("b")
        #expect(await catalog.hasMoved())
        #expect(try await catalog.objects(forceRefresh: true).allSatisfy { $0.catalog == "b" })
        #expect(await catalog.listedDatabase == "b")
        #expect(await !catalog.listsProfileDatabase)
        #expect(await !catalog.hasMoved())
        await connection.use("a")
        _ = try await catalog.objects(forceRefresh: true)
        #expect(await catalog.listsProfileDatabase)
    }

    /// Half of the names from each database would be a list of neither.
    @Test func aMoveDuringAListStartsItAgain() async throws {
        await connection.moveDuringLists(to: ["b"])
        let catalog = SchemaCatalog(session: makeSession())
        #expect(Set(try await catalog.objects().map(\.name)) == ["t", "only_b"])
        #expect(await catalog.listedDatabase == "b")
    }

    @Test func aListThatNeverSettlesFails() async {
        await connection.moveDuringLists(to: ["b", "a", "b"])
        await #expect(throws: DriverError.self) { try await SchemaCatalog(session: makeSession()).objects() }
    }

    /// Another database's objects would read as a change of the whole schema
    /// of the profile.
    @Test func onlyTheProfilesDatabaseIsRecorded() async throws {
        let snapshots = Snapshots()
        let catalog = SchemaCatalog(session: makeSession(), snapshotSink: snapshots)
        _ = try await catalog.objects()
        await connection.use("b")
        _ = try await catalog.objects(forceRefresh: true)
        await connection.use("a")
        _ = try await catalog.objects(forceRefresh: true)
        #expect(snapshots.names == [["only_a", "t"], ["only_a", "t"]])
    }

    /// A backup of everything reads the list again, and must not take the
    /// list of the database the connection moved to.
    @Test func backupOfTheWholeDatabaseIsRefusedInAnother() async throws {
        await connection.use("b")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-moved-\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: file) }
        var refusal: (any Error)?
        do {
            try await BackupService.backupSQL(session: makeSession().requiring(database: "a"), to: file)
        } catch { refusal = error }
        #expect(Self.isRefusal(refusal))
        #expect(await ranElsewhere() == [])
    }

    /// There the qualified name reaches the object wherever the connection is.
    @Test func namesThatCarryTheDatabaseNeedNoBinding() async throws {
        let connection = SwitchingConnection(["a": ["t"], "b": []], current: "a", objectNamesCarryDatabase: true)
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .mysql, name: "switching"),
            connection: connection, capabilities: SQLServerDriver.capabilities, dialect: SQLServerDriver.dialect,
            driverDisplayName: "Switching", tunnel: nil, recordHistory: false
        )
        let object = try #require(try await SchemaCatalog(session: session).objects().first)
        #expect(object == SchemaObject(kind: .table, name: "t", database: "a"))
        await connection.use("b")
        for try await _ in QueryService.selectAll(table: object.ref, on: session) {}
        #expect(await connection.sent.map(\.database) == ["b"])
    }
}
