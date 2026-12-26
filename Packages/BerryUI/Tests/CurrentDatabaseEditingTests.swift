import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// Which editor results can be edited, and which tab a sidebar object opens,
/// on a connection that a `USE` moved from the database `a` to `b`.
@MainActor
@Suite("Editing after USE")
struct CurrentDatabaseEditingTests {
    private func makeSession(objectNamesCarryDatabase: Bool = false, profileID: UUID? = nil) -> (Session, SwitchingConnection) {
        let connection = SwitchingConnection(
            ["a": ["t"], "b": ["t", "only_b"]], current: "a", objectNamesCarryDatabase: objectNamesCarryDatabase
        )
        let session = Session(
            id: UUID(), profileID: profileID, isProduction: false, config: ConnectionConfig(driver: .sqlserver, name: "switching"),
            connection: connection, capabilities: SQLServerDriver.capabilities, dialect: SQLServerDriver.dialect,
            driverDisplayName: "Switching", tunnel: nil, recordHistory: false
        )
        return (session, connection)
    }

    private func read(_ sql: String, on session: Session) -> ResultBuffer {
        let buffer = ResultBuffer()
        buffer.consume(QueryService.execute(sql, on: session, autoLimit: nil))
        return buffer
    }

    /// With the list of `a` shown, a bare name means its table only where the
    /// statement ran in `a`, and a name with a database only in `a` itself.
    /// A name with four parts is a table of a linked server.
    @Test(arguments: [
        (sql: "SELECT * FROM t", ranIn: "a", isEditable: true),
        ("SELECT * FROM dbo.t", "a", true),
        ("SELECT * FROM t", "b", false),
        ("SELECT * FROM dbo.t", "b", false),
        ("SELECT * FROM a.dbo.t", "b", true),
        ("SELECT * FROM a..t", "a", true),
        ("SELECT * FROM b.dbo.t", "a", false),
        ("SELECT * FROM b..t", "a", false),
        ("SELECT * FROM linked.a.dbo.t", "a", false),
        ("SELECT * FROM linked.a..t", "a", false),
    ])
    func onlyRowsOfTheListedDatabaseAreEditable(sql: String, ranIn database: String, isEditable: Bool) async throws {
        let (session, connection) = makeSession()
        let catalog = SchemaCatalog(session: session)
        let objects = try await catalog.objects()
        await connection.use(database)
        let buffer = read(sql, on: session)
        await buffer.waitUntilFinished()
        // The table's columns are read from the listed database.
        await connection.use("a")

        let editing = ResultEditState()
        await editing.resolve(sql: sql, buffer: buffer, objects: objects, catalog: catalog)

        #expect(editing.canEdit == isEditable)
        #expect(editing.canInsert == isEditable)
        #expect((editing.readOnlyReason == nil) == isEditable)
        #expect(editing.requiredDatabase == (isEditable && !sql.contains("a.") ? "a" : nil))
    }

    @Test(arguments: [
        (sql: "SELECT * FROM t", ranIn: "a", isEditable: true),
        ("SELECT * FROM t", "b", false),
        ("SELECT * FROM a.t", "b", true),
    ])
    func aNameThatCarriesTheDatabaseIsEnough(sql: String, ranIn database: String, isEditable: Bool) async throws {
        let (session, connection) = makeSession(objectNamesCarryDatabase: true)
        let catalog = SchemaCatalog(session: session)
        let objects = try await catalog.objects()
        await connection.use(database)

        let editing = ResultEditState()
        await editing.resolve(sql: sql, buffer: read(sql, on: session), objects: objects, catalog: catalog)

        #expect(editing.canEdit == isEditable)
    }

    /// The list is read again after the run that moved the connection, which
    /// can be after the result was first looked at.
    @Test(arguments: ["t", "only_b"])
    func aResultBecomesEditableOnceItsDatabaseIsListed(table: String) async throws {
        let (session, connection) = makeSession()
        let catalog = SchemaCatalog(session: session)
        let stale = try await catalog.objects()
        await connection.use("b")
        let sql = "SELECT * FROM \(table)"
        let buffer = read(sql, on: session)
        let editing = ResultEditState()
        await editing.resolve(sql: sql, buffer: buffer, objects: stale, catalog: catalog)
        #expect(!editing.canInsert)

        await editing.resolve(sql: sql, buffer: buffer, objects: try await catalog.objects(forceRefresh: true), catalog: catalog)

        #expect(editing.canEdit)
        #expect(editing.readOnlyReason == nil)
        #expect(editing.resolvedTable == TableRef(database: "dbo", name: table, catalog: "b"))
    }

    /// `SELECT * FROM t; USE b` moves the connection before the table's
    /// columns are read. A row could then be added but not saved.
    @Test func aMoveBeforeTheColumnsAreReadLeavesTheResultReadOnly() async throws {
        let (session, connection) = makeSession()
        let catalog = SchemaCatalog(session: session)
        let objects = try await catalog.objects()
        let sql = "SELECT * FROM t"
        let buffer = read(sql, on: session)
        await buffer.waitUntilFinished()
        await connection.use("b")

        let editing = ResultEditState()
        await editing.resolve(sql: sql, buffer: buffer, objects: objects, catalog: catalog)
        #expect(!editing.canInsert)
        #expect(editing.readOnlyReason != nil)

        await connection.use("a")
        await editing.resolve(sql: sql, buffer: buffer, objects: objects, catalog: catalog)
        #expect(editing.canEdit)
        #expect(editing.readOnlyReason == nil)
        #expect(editing.requiredDatabase == "a")
    }

    @Test func tablesOfTwoDatabasesHaveTheirOwnTabs() {
        func ids(_ catalog: String?) -> [String] {
            [
                WorkspaceTab.table(TableTabState(
                    object: SchemaObject(kind: .table, name: "t", database: "dbo", catalog: catalog)
                )).id,
                WorkspaceTab.alterTable(TableDesignDraft(TableDesign(name: "t", database: "dbo", catalog: catalog))).id,
            ]
        }
        #expect(Set(ids("a") + ids("b")).count == 4)
        #expect(ids(nil) == ["table:dbo.table.t", "alter:dbo.t"])
    }

    /// Opened from a list older than the `USE`, the tab shows why it is empty
    /// and works after a reload once the connection is back.
    @Test func aTabOpenedFromAStaleListWorksAfterMovingBack() async throws {
        let (session, connection) = makeSession()
        let catalog = SchemaCatalog(session: session)
        let object = try #require(try await catalog.objects().first)
        await connection.use("b")
        let grid = TableTabState(object: object)
        grid.load(session: session, catalog: catalog)
        await grid.buffer.waitUntilFinished()
        #expect(grid.buffer.rows.isEmpty)
        #expect(!grid.canEdit)

        await connection.use("a")
        grid.reload(session: session)
        await grid.buffer.waitUntilFinished()
        while !grid.detailLoaded { await Task.yield() }

        #expect(grid.canEdit)
        #expect(grid.buffer.rows == [[.int(1), .text("a")]])
    }

    /// The whole table is read again for an export, from the same database.
    @Test func anExportReadsTheDatabaseTheRowsCameFrom() async throws {
        let (session, connection) = makeSession()
        let object = try #require(try await SchemaCatalog(session: session).objects().first)
        let grid = TableTabState(object: object)
        grid.reload(session: session)
        await grid.buffer.waitUntilFinished()
        #expect(grid.exportSource(session: session).query?.session.requiredDatabase == "a")

        let result = EditorResult(
            sql: "SELECT * FROM t", buffer: read("SELECT * FROM t", on: session), origin: .run, sessionID: session.id,
            rowLimit: nil
        )
        await result.buffer.waitUntilFinished()
        #expect(result.exportSource(session: session).query?.session.requiredDatabase == "a")

        await connection.use("b")
        grid.reload(session: session)
        await grid.buffer.waitUntilFinished()
        guard case .failed = grid.buffer.state else {
            Issue.record("the grid read the other database")
            return
        }
    }

    /// The history is of the profile's own database. After a `USE` a table of
    /// the same name is another one, unless its name says which it is.
    @Test(arguments: [false, true])
    func theHistoryIsNotOfferedForAnotherDatabasesTable(objectNamesCarryDatabase: Bool) async throws {
        let (session, connection) = makeSession(objectNamesCarryDatabase: objectNamesCarryDatabase, profileID: UUID())
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        #expect(vm.intelligenceEntitled)
        vm.session = session
        vm.catalog = SchemaCatalog(session: session)
        try await vm.refreshObjects()
        let own = try #require(vm.objects.first { $0.name == "t" })
        let key = SchemaObjectKey(own)
        #expect(vm.canHaveHistory(own) && vm.listedObject(key) == own)

        await connection.use("b")
        try await vm.refreshObjects()
        let other = try #require(vm.objects.first { $0.name == "t" })
        #expect(vm.canHaveHistory(other) == objectNamesCarryDatabase)
        #expect(vm.listedObject(key) == nil)

        await connection.use("a")
        try await vm.refreshObjects()
        #expect(vm.canHaveHistory(own) && vm.listedObject(key) == own)
    }
}
