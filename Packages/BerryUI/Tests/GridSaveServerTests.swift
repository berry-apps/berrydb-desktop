import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// A grid saves its edits on a real server and shows what the server made of
/// them. The tables are read and changed behind the grid's back through a
/// connection of their own.
@MainActor
private struct GridOnServer {
    /// How an engine spells the parts of the two tables that differ.
    struct Spelling {
        let driver: any DatabaseDriver.Type
        /// A column the server fills with `name` in capitals.
        let upperName: String
        let generatedKey: String
    }

    let session: Session
    let observer: any DriverConnection
    /// `(code, name, upper_name, c)` keyed by the text `code`; `c` has the
    /// default 'x'. Holds the rows a, b and c.
    let texts: String
    /// `(id, name)` where the server numbers the rows. Holds one row.
    let numbered: String

    static func with(
        _ spelling: Spelling, _ server: TestServer, _ body: (GridOnServer) async throws -> Void
    ) async throws {
        DriverRegistry.register(spelling.driver)
        let config = ConnectionConfig(
            driver: spelling.driver.id, name: "grid", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
        let observer = try await spelling.driver.init().connect(config)
        let manager = ConnectionManager()
        let session = try await manager.open(config)
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let grid = GridOnServer(
            session: session, observer: observer, texts: "berry_grid_\(suffix)", numbered: "berry_numbered_\(suffix)"
        )
        // Held until the tables are dropped.
        var failure: (any Error)?
        do {
            for sql in [
                """
                CREATE TABLE \(grid.texts) (code VARCHAR(20) NOT NULL PRIMARY KEY, name VARCHAR(50) NULL,
                upper_name \(spelling.upperName), c VARCHAR(20) NULL DEFAULT 'x')
                """,
                "INSERT INTO \(grid.texts) (code, name) VALUES ('a', 'one'), ('b', 'two'), ('c', 'three')",
                "CREATE TABLE \(grid.numbered) (id \(spelling.generatedKey), name VARCHAR(50) NULL)",
                "INSERT INTO \(grid.numbered) (name) VALUES ('one')",
            ] { try await grid.behindTheGrid(sql) }
            try await body(grid)
        } catch {
            failure = error
        }
        await manager.close(session.id)
        for table in [grid.texts, grid.numbered] { _ = try? await grid.behindTheGrid("DROP TABLE \(table)") }
        await observer.close()
        if let failure { throw failure }
    }

    @discardableResult
    func behindTheGrid(_ sql: String) async throws -> [[BerryValue]] {
        try await Self.rows(observer.execute(sql))
    }

    private static func rows(_ stream: AsyncThrowingStream<ResultEvent, Error>) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in stream {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    private func open(_ table: String) async throws -> TableTabState {
        let catalog = SchemaCatalog(session: session)
        let object = try #require(try await catalog.objects().first { $0.name == table })
        let grid = TableTabState(object: object)
        grid.load(session: session, catalog: catalog)
        await grid.buffer.waitUntilFinished()
        while !grid.detailLoaded { try await Task.sleep(for: .milliseconds(5)) }
        #expect(grid.canEdit)
        return grid
    }

    private func row(_ key: BerryValue, in grid: TableTabState) throws -> Int {
        try #require(grid.buffer.rows.firstIndex { $0[0] == key }, "\(key) in \(grid.buffer.rows)")
    }

    // MARK: What each engine is asked

    /// The changed and the new row show the column the server computes. The
    /// row that was not touched is not read, so it still shows what it did.
    func savedRowsAreReadBack() async throws {
        let grid = try await open(texts)
        grid.stageEdit(row: try row(.text("a"), in: grid), column: 1, text: "first")
        grid.stageDeleteRows([try row(.text("b"), in: grid)])
        grid.addInsertRow()
        // Typed digits in a text key: the server stores and compares text.
        grid.stageEdit(row: grid.buffer.rowCount, column: 0, text: "42")
        grid.stageEdit(row: grid.buffer.rowCount, column: 1, text: "new")
        try await behindTheGrid("UPDATE \(texts) SET name = 'elsewhere' WHERE code = 'c'")

        await grid.save(on: session)

        #expect(grid.applyError == nil)
        #expect(grid.staging.savedRowsNote == nil)
        #expect(grid.pendingCount == 0)
        #expect(Set(grid.buffer.rows) == [
            [.text("a"), .text("first"), .text("FIRST"), .text("x")],
            [.text("c"), .text("three"), .text("THREE"), .text("x")],
            [.text("42"), .text("new"), .text("NEW"), .text("x")],
        ])
        #expect(Set(try await behindTheGrid("SELECT code, name FROM \(texts)")) == [
            [.text("a"), .text("first")], [.text("c"), .text("elsewhere")], [.text("42"), .text("new")],
        ])
    }

    /// Only the server knows the key of the new row, so all rows are read.
    func aRowTheServerNumberedIsReadBack() async throws {
        let grid = try await open(numbered)
        grid.addInsertRow()
        grid.stageEdit(row: grid.buffer.rowCount, column: 1, text: "two")
        await grid.save(on: session)
        #expect(grid.applyError == nil)
        #expect(grid.staging.savedRowsNote == nil)
        let added = try #require(grid.buffer.rows.firstIndex { $0[1] == .text("two") })
        #expect(!grid.buffer.rows[added][0].isNull)

        // The new row has its key, so it can be changed right away.
        grid.stageEdit(row: added, column: 1, text: "changed")
        await grid.save(on: session)
        #expect(grid.applyError == nil)
        #expect(Set(try await behindTheGrid("SELECT name FROM \(numbered)")) == [[.text("one")], [.text("changed")]])
    }

    /// NULL that was chosen wins over the column's default, and a cell nobody
    /// touched gets the default.
    func nullAndDefaultAreStoredApart() async throws {
        let grid = try await open(texts)
        for code in ["left", "null", "back"] {
            let row = grid.buffer.rowCount + grid.insertedRows.count
            grid.addInsertRow()
            grid.stageEdit(row: row, column: 0, text: code)
            if code != "left" { grid.stageNull(row: row, column: 3) }
            if code == "back" { grid.useDefault(row: row, column: 3) }
        }
        await grid.save(on: session)
        #expect(grid.applyError == nil)
        for (code, stored) in [("left", BerryValue.text("x")), ("null", .null), ("back", .text("x"))] {
            #expect(try await behindTheGrid("SELECT c FROM \(texts) WHERE code = '\(code)'") == [[stored]], "\(code)")
            #expect(grid.buffer.rows[try row(.text(code), in: grid)][3] == stored, "\(code)")
        }
    }

    /// The rows are read back inside the user's transaction, where the edits
    /// are visible, and it stays open for them to end.
    func anOpenTransactionStaysTheUsers() async throws {
        let transaction = TransactionController(session: session)
        #expect(await transaction.begin(session: session))
        let grid = try await open(texts)
        grid.stageEdit(row: try row(.text("a"), in: grid), column: 1, text: "first")
        await grid.save(on: session)
        #expect(grid.applyError == nil)
        #expect(grid.staging.savedRowsNote == nil)
        #expect(grid.buffer.rows[try row(.text("a"), in: grid)][2] == .text("FIRST"))
        #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)

        #expect(await transaction.rollback(session: session))
        #expect(try await behindTheGrid("SELECT name FROM \(texts) WHERE code = 'a'") == [[.text("one")]])
    }
}

@MainActor
@Suite("Grid save on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct GridSavePostgresTests {
    private let spelling = GridOnServer.Spelling(
        driver: PostgresDriver.self, upperName: "VARCHAR(50) GENERATED ALWAYS AS (upper(name)) STORED",
        generatedKey: "SERIAL PRIMARY KEY"
    )

    @Test(arguments: TestServer.postgresFamily)
    func savedRowsAreReadBack(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.savedRowsAreReadBack() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aRowTheServerNumberedIsReadBack(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowTheServerNumberedIsReadBack() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func nullAndDefaultAreStoredApart(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.nullAndDefaultAreStoredApart() }
    }

    @Test(arguments: TestServer.postgresFamily)
    func anOpenTransactionStaysTheUsers(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.anOpenTransactionStaysTheUsers() }
    }
}

@MainActor
@Suite("Grid save on MySQL", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct GridSaveMySQLTests {
    private let spelling = GridOnServer.Spelling(
        driver: MySQLDriver.self, upperName: "VARCHAR(50) GENERATED ALWAYS AS (UPPER(name)) STORED",
        generatedKey: "INT AUTO_INCREMENT PRIMARY KEY"
    )

    @Test(arguments: TestServer.mysqlFamily)
    func savedRowsAreReadBack(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.savedRowsAreReadBack() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aRowTheServerNumberedIsReadBack(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowTheServerNumberedIsReadBack() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func nullAndDefaultAreStoredApart(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.nullAndDefaultAreStoredApart() }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func anOpenTransactionStaysTheUsers(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.anOpenTransactionStaysTheUsers() }
    }
}

/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@MainActor
@Suite("Grid save on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct GridSaveSQLServerTests {
    private let spelling = GridOnServer.Spelling(
        driver: SQLServerDriver.self, upperName: "AS UPPER(name)", generatedKey: "INT IDENTITY PRIMARY KEY"
    )

    @Test(arguments: TestServer.sqlServerFamily)
    func savedRowsAreReadBack(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.savedRowsAreReadBack() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aRowTheServerNumberedIsReadBack(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.aRowTheServerNumberedIsReadBack() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func nullAndDefaultAreStoredApart(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.nullAndDefaultAreStoredApart() }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func anOpenTransactionStaysTheUsers(server: TestServer) async throws {
        try await GridOnServer.with(spelling, server) { try await $0.anOpenTransactionStaysTheUsers() }
    }
}
