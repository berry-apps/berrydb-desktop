import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryUI

/// A table tab holds at most the first thousand rows of its table, so its
/// export reads the table again instead of writing what the grid holds.
@MainActor
@Suite("Export from a table tab")
struct TableExportTests {
    private static let people = RecordedConnection.Reply.rows(
        "FROM \"people\"", columns: ["id", "name"], rows: [[.int(1), .text("An")], [.int(2), .text("Binh")]]
    )

    private func tab(_ name: String = "people") -> TableTabState {
        TableTabState(object: SchemaObject(kind: .table, name: name))
    }

    private func sqliteSession(rows: Int) async throws -> (Session, String) {
        let path = NSTemporaryDirectory() + "berry-table-export-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        let connection = try await SQLiteDriver().connect(.sqlite(path: path))
        for sql in [
            "CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT)",
            """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(rows))
            INSERT INTO people SELECT i, 'name ' || i FROM n
            """,
        ] {
            for try await _ in connection.execute(sql) {}
        }
        return (RowExportFixture.session(on: connection, driver: .sqlite), path)
    }

    @Test func exportRequeriesWithoutLimit() async throws {
        let (session, path) = try await sqliteSession(rows: 5000)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let fixture = RowExportFixture()
        defer { fixture.removeFile() }
        let state = tab()
        state.reload(session: session)
        await state.buffer.waitUntilFinished()
        #expect(state.buffer.rowCount == 1000)

        #expect(await fixture.export(state.exportSource(session: session)) == .finished(rowCount: 5000))

        let lines = try fixture.fileText().split(separator: "\n")
        #expect(lines.count == 5001)
        #expect(lines.first == "id,name")
        #expect(lines.last == "5000,name 5000")
        await session.connection.close()
    }

    @Test func sqlExportRequeriesWithoutLimit() async throws {
        let (session, path) = try await sqliteSession(rows: 2500)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let fixture = RowExportFixture()
        defer { fixture.removeFile() }
        let state = tab()
        state.reload(session: session)
        await state.buffer.waitUntilFinished()

        let outcome = await fixture.export(
            state.exportSource(session: session),
            format: .sqlInsert(table: TableRef(name: "people"), dialect: SQLiteDialect(), batchSize: 1)
        )

        #expect(outcome == .finished(rowCount: 2500))
        let text = try fixture.fileText()
        let statementCount = text.components(separatedBy: "INSERT INTO \"people\"").count - 1
        #expect(statementCount == 2500)
        let hasLastRow = text.contains("(2500, 'name 2500')")
        #expect(hasLastRow)
        await session.connection.close()
    }

    /// The filter field can hold text that was never submitted. The file has
    /// the rows of the filter the grid was loaded with.
    @Test func exportKeepsFilterAndSort() async throws {
        let fixture = RowExportFixture(replies: [Self.people])
        defer { fixture.removeFile() }
        let state = tab()
        state.setFilterAndReload("city = 'Hanoi'", session: fixture.session)
        await state.buffer.waitUntilFinished()
        state.sort(by: "name", ascending: false, session: fixture.session)
        await state.buffer.waitUntilFinished()
        state.filterClause = "city = 'Hue'"

        #expect(await fixture.export(state.exportSource(session: fixture.session)) == .finished(rowCount: 2))

        let query = "SELECT * FROM \"people\" WHERE city = 'Hanoi' ORDER BY \"name\" DESC"
        #expect(fixture.connection.statements.suffix(2) == [query + " LIMIT 1000", query])
    }

    /// The definition of MySQL names no database, that of PostgreSQL names
    /// the schema, and the rows follow it.
    @Test(arguments: [(DriverID.mysql, true, nil), (.mysql, false, "shop"), (.postgres, true, "shop")] as [(DriverID, Bool, String?)])
    func rowsGoIntoTheTableTheFileMakes(driver: DriverID, hasDDL: Bool, database: String?) {
        let definition = SQLExportSheet.Definition(ddl: hasDDL ? "CREATE TABLE people (id int);" : nil)
        #expect(definition.target(for: TableRef(database: "shop", name: "people"), driver: driver).database == database)
    }

    @Test(arguments: [
        ("-- The engine is left out.\nCREATE TABLE people (id int);", "The engine is left out."),
        ("CREATE TABLE people (id int) COMMENT = '-- none';", nil), (nil, nil),
    ] as [(String?, String?)])
    func aDefinitionWithoutAPartIsTold(ddl: String?, warning: String?) {
        #expect(SQLExportSheet.Definition(ddl: ddl).warning == warning)
    }

    /// The rows of a view go into a table, since most views take no INSERT.
    @Test func aViewIsExportedAsATable() async throws {
        let (session, path) = try await sqliteSession(rows: 1)
        defer { try? FileManager.default.removeItem(atPath: path) }
        for try await _ in session.connection.execute("CREATE VIEW names AS SELECT name FROM people") {}
        let ddl = try #require(await SQLExportSheet.Definition.read(of: SchemaObject(kind: .view, name: "names"), on: session).ddl)
        #expect(ddl.hasPrefix("CREATE TABLE \"names\""))
        #expect(ddl.hasSuffix(";"))
        await session.connection.close()
    }

    /// The values of a MySQL TIMESTAMP column depend on the session, so the
    /// table is read again in UTC and the file says so. The rows of the grid
    /// stay in the time zone they were read in, and so does their file.
    @Test func aTableIsReadAgainInAZoneOfTheExport() async throws {
        let fixture = RowExportFixture(driver: .mysql, replies: [Self.people])
        defer { fixture.removeFile() }
        let state = tab()
        state.setFilterAndReload("id > 1", session: fixture.session)
        await state.buffer.waitUntilFinished()
        let definition = SQLExportSheet.Definition(ddl: "CREATE TABLE here;", rules: TableInsertRules(
            opening: ["SET HERE;"], closing: ["SET BACK;"], wholeTable: .init(
                columns: "id, utc(at) AS at", opening: ["SET UTC;"], closing: ["SET BACK FROM UTC;"], createTable: "CREATE TABLE utc"
            )
        ))

        let whole = definition.forWholeTable(state.exportSource(session: fixture.session))
        #expect(whole.source.query?.sql == "SELECT id, utc(at) AS at FROM \"people\" WHERE id > 1")
        #expect(whole.definition.rules.opening == ["SET UTC;"] && whole.definition.rules.closing == ["SET BACK FROM UTC;"])
        #expect(whole.definition.ddl == "CREATE TABLE utc;")

        let loaded = definition.forWholeTable(state.exportSource(session: nil))
        #expect(loaded.source.query == nil && loaded.definition.rules.opening == ["SET HERE;"])
        #expect(loaded.definition.ddl == "CREATE TABLE here;")
        let plain = SQLExportSheet.Definition().forWholeTable(state.exportSource(session: fixture.session))
        #expect(plain.source.query?.sql == "SELECT * FROM \"people\" WHERE id > 1")
    }

    @Test func exportIsNotRecordedInHistory() async throws {
        let fixture = RowExportFixture(recordHistory: true, replies: [Self.people])
        defer { fixture.removeFile() }
        let state = tab()
        state.reload(session: fixture.session)
        await state.buffer.waitUntilFinished()

        let recorded = try await HistoryRecorder.statements(of: fixture.session, control: "SELECT 'control'") {
            _ = await fixture.export(state.exportSource(session: fixture.session))
        }

        #expect(fixture.connection.statements.contains("SELECT * FROM \"people\""))
        #expect(!recorded.contains { $0.contains("people") })
    }

    @Test func loadedRowsAreExportedWithoutAStatement() async throws {
        let fixture = RowExportFixture(replies: [Self.people])
        defer { fixture.removeFile() }
        let state = tab()
        state.reload(session: fixture.session)
        await state.buffer.waitUntilFinished()

        let outcome = await fixture.export(state.exportSource(session: fixture.session), everyRow: false)

        #expect(outcome == .finished(rowCount: 2))
        #expect(try fixture.fileText() == "id,name\n1,An\n2,Binh\n")
        #expect(fixture.connection.statements.count == 1)
    }

    /// A row that was saved after `SET time_zone` is in another zone than the
    /// others, and the file would name one for all.
    @Test func rowsOfTwoTimeZonesAreNotExportedAsSQL() async throws {
        let fixture = RowExportFixture()
        defer { fixture.removeFile() }
        var stats = QueryStats(rowsAffected: nil, duration: .zero)
        stats.timestampZones = ["Europe/Berlin"]
        let end = stats, columns = [ColumnMeta(name: "id", declaredType: "")]
        let state = tab()
        state.buffer.consume(AsyncThrowingStream { continuation in
            continuation.yield(.columns(columns))
            continuation.yield(.rows([[.int(1)]]))
            continuation.yield(.complete(end))
            continuation.finish()
        })
        await state.buffer.waitUntilFinished()
        var rules = TableInsertRules()
        rules.opening = ["SET SESSION time_zone = 'Europe/Berlin';"]
        let table = TableRef(name: "visits"), source = state.exportSource(session: nil)
        let format = ExportFormat.sqlInsert(table: table, dialect: TestSQLDialect(), rules: rules)

        #expect(await fixture.export(source, format: format) == .finished(rowCount: 1))
        fixture.removeFile()
        state.buffer.merge(changed: [0: [.int(2)]], removed: [], added: [], readIn: ["Asia/Tokyo"])
        #expect(await fixture.export(source, format: format) == .failed(MixedTimeZonesError().localizedDescription))
        #expect(!fixture.fileExists)
        let withoutTimes = ExportFormat.sqlInsert(table: table, dialect: TestSQLDialect())
        #expect(await fixture.export(source, format: withoutTimes) == .finished(rowCount: 1))
    }

    /// The filter is text the user wrote, and it can carry a second
    /// statement or a call that changes something. An export must not run
    /// that once more. Whether MySQL ends the string at `\'` depends on the
    /// session's `sql_mode`, so what follows it could be a statement.
    @Test(arguments: [
        (DriverID.postgres, "1 = 1; INSERT INTO log VALUES (1)"),
        (.postgres, "id = nextval('people_id_seq')"),
        (.mysql, #"name = 'O\'Brien'"#),
    ])
    func filterThatDoesMoreThanReadExportsLoadedRowsOnly(driver: DriverID, filter: String) async throws {
        let fixture = RowExportFixture(driver: driver, replies: [Self.people])
        defer { fixture.removeFile() }
        let state = tab()
        state.setFilterAndReload(filter, session: fixture.session)
        await state.buffer.waitUntilFinished()

        let source = state.exportSource(session: fixture.session)

        #expect(source.query == nil)
        #expect(source.loadedRowsOnlyReason != nil)
        #expect(await fixture.export(source) == .finished(rowCount: 2))
        #expect(fixture.connection.statements.count == 1)
    }

    /// Other engines read this backslash as a character of its own, which is
    /// enough to refuse an editor statement. Either way it is one string.
    @Test func filterInTheEnginesOwnDialectStillExportsTheWholeTable() async throws {
        let fixture = RowExportFixture(driver: .mysql, replies: [Self.people])
        let state = tab()
        state.setFilterAndReload(#"name LIKE '50\%'"#, session: fixture.session)
        await state.buffer.waitUntilFinished()

        #expect(state.exportSource(session: fixture.session).query != nil)
    }

    /// The classifier trusts no text with a control character in it. A table
    /// name can hold one, and without a filter there is nothing to distrust.
    @Test func tableWithAnOddNameStillExportsTheWholeTable() async throws {
        let fixture = RowExportFixture()
        let state = tab("odd\u{01}name")
        state.reload(session: fixture.session)
        await state.buffer.waitUntilFinished()
        #expect(state.exportSource(session: fixture.session).query != nil)

        state.setFilterAndReload("id = 1", session: fixture.session)
        await state.buffer.waitUntilFinished()
        #expect(state.exportSource(session: fixture.session).query == nil)
    }

    @Test func tabWithoutAConnectionExportsLoadedRowsOnly() async throws {
        let fixture = RowExportFixture(replies: [Self.people])
        defer { fixture.removeFile() }
        let state = tab()
        state.reload(session: fixture.session)
        await state.buffer.waitUntilFinished()

        let source = state.exportSource(session: nil)

        #expect(source.query == nil)
        #expect(await fixture.export(source) == .finished(rowCount: 2))
    }

    /// Rows read again for the export get the same protection from
    /// spreadsheet formulas as rows already in the grid, and the option that
    /// turns it off still does.
    @Test(arguments: [
        (true, "id,name\n-5,\"'=1+1\"\n"), (false, "id,name\n-5,=1+1\n"),
    ])
    func rowsReadAgainKeepTheFormulaProtection(isProtected: Bool, expected: String) async throws {
        let fixture = RowExportFixture(replies: [
            .rows("FROM \"people\"", columns: ["id", "name"], rows: [[.int(-5), .text("=1+1")]]),
        ])
        defer { fixture.removeFile() }
        let state = tab()
        state.reload(session: fixture.session)
        await state.buffer.waitUntilFinished()

        let outcome = await fixture.export(
            state.exportSource(session: fixture.session), format: .csv(formulaProtection: isProtected)
        )

        #expect(outcome == .finished(rowCount: 1))
        #expect(fixture.connection.statements.last == "SELECT * FROM \"people\"")
        #expect(try fixture.fileText() == expected)
    }

    // MARK: Cancelling and failing

    @Test(.timeLimit(.minutes(5)))
    func cancelStopsTheExportAndLeavesNoFile() async throws {
        let gate = HoldGate()
        let fixture = RowExportFixture(replies: [Self.people]) { sql in
            if !sql.contains("LIMIT") { await gate.hold() }
        }
        defer { fixture.removeFile() }
        let state = tab()
        state.reload(session: fixture.session)
        await state.buffer.waitUntilFinished()
        let run = ExportRun(confirmBilledRead: { _ in true })
        run.start(
            state.exportSource(session: fixture.session).rows(everyRow: true),
            to: ExportDestination(url: fixture.file, format: .csv())
        )
        await gate.waitUntilHeld()
        #expect(run.isRunning)

        run.cancel()
        await run.waitUntilFinished()
        await gate.release()

        #expect(run.state == .cancelled)
        #expect(!fixture.fileExists)
    }

    @Test func failedExportReportsTheServersError() async throws {
        let fixture = RowExportFixture(replies: [
            .rows("LIMIT 1000", columns: ["id"], rows: [[.int(1)]]),
            .fails("FROM \"people\"", with: DriverError.queryFailed(message: "disk full", code: nil)),
        ])
        defer { fixture.removeFile() }
        let state = tab()
        state.reload(session: fixture.session)
        await state.buffer.waitUntilFinished()

        let outcome = await fixture.export(state.exportSource(session: fixture.session))

        guard case .failed(let message) = outcome else {
            Issue.record("expected a failure, got \(outcome)")
            return
        }
        #expect(message.contains("disk full"))
        #expect(!fixture.fileExists)
    }

    // MARK: Workbook

    @Test func aWorkbookNamesTheColumnsWrittenAsText() async throws {
        let fixture = RowExportFixture(replies: [.rows(
            "FROM \"people\"", columns: ["id", "name"], rows: [[.int(1_234_567_890_123_456), .text("An")]]
        )])
        defer { fixture.removeFile() }
        let state = tab()
        state.reload(session: fixture.session)
        await state.buffer.waitUntilFinished()
        let run = ExportRun()

        for rows in [state.exportSource(session: fixture.session).rows(everyRow: false), .every(ExportQuery(sql: "SELECT * FROM \"people\"", session: fixture.session))] {
            run.start(rows, to: ExportDestination(url: fixture.file, format: .xlsx(sheetName: "orders")))
            await run.waitUntilFinished()

            #expect(run.state == .finished(rowCount: 1))
            #expect(run.columnsWrittenAsText == ["id"])
            #expect(try Data(contentsOf: fixture.file).prefix(4) == Data([0x50, 0x4B, 0x03, 0x04]))
        }
    }

    @Test func aWorkbookThatCannotHoldACellSaysWhichAndKeepsNoFile() async throws {
        let fixture = RowExportFixture(replies: [.rows(
            "FROM \"people\"", columns: ["id", "bio"], rows: [[.int(1), .text("short")], [.int(2), .text(String(repeating: "x", count: 40_000))]]
        )])
        defer { fixture.removeFile() }
        let state = tab()
        state.reload(session: fixture.session)
        await state.buffer.waitUntilFinished()

        let outcome = await fixture.export(state.exportSource(session: fixture.session), format: .xlsx(sheetName: "orders"))

        #expect(outcome == .failed(WorkbookExportError.cellTooLong(column: "bio", row: 2, length: 40_000).message))
        #expect(!fixture.fileExists)
    }

    // MARK: Billed reads

    @Test func dynamoDBProductionExportAsksBeforeReadingTheTable() async throws {
        let fixture = RowExportFixture(driver: .dynamodb, isProduction: true, replies: [Self.people])
        defer { fixture.removeFile() }
        let state = tab()
        state.reload(session: fixture.session)
        await state.buffer.waitUntilFinished()
        let sentByTheGrid = fixture.connection.statements.count
        let source = state.exportSource(session: fixture.session)

        let declined = await fixture.export(source, confirming: { _ in false })
        #expect(declined == .cancelled)
        #expect(fixture.connection.statements.count == sentByTheGrid)
        #expect(!fixture.fileExists)

        var asked: [String] = []
        let accepted = await fixture.export(source, confirming: { query in
            asked.append(query.sql)
            return true
        })
        #expect(accepted == .finished(rowCount: 2))
        #expect(asked == ["SELECT * FROM \"people\""])
        #expect(fixture.connection.statements.count == sentByTheGrid + 1)
    }

    /// The loaded rows are already paid for, a table off production is the
    /// user's own to read, and other engines do not bill a read.
    @Test(arguments: [
        (DriverID.dynamodb, true, false), (.dynamodb, false, true), (.postgres, true, true),
    ])
    func otherExportsDoNotAsk(driver: DriverID, isProduction: Bool, everyRow: Bool) async throws {
        let fixture = RowExportFixture(driver: driver, isProduction: isProduction, replies: [Self.people])
        defer { fixture.removeFile() }
        let state = tab()
        state.reload(session: fixture.session)
        await state.buffer.waitUntilFinished()

        // The fixture's own confirmation records an issue when it is asked.
        let outcome = await fixture.export(state.exportSource(session: fixture.session), everyRow: everyRow)

        #expect(outcome == .finished(rowCount: 2))
    }
}

/// Keeps a statement running until the test lets it go.
actor HoldGate {
    private var isHeld = false
    private var isReleased = false

    func hold() async {
        isHeld = true
        while !isReleased, !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }
    }

    func waitUntilHeld() async {
        while !isHeld { try? await Task.sleep(nanoseconds: 1_000_000) }
    }

    func release() { isReleased = true }
}
