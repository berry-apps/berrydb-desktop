import BerryCore
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryGraph

private let scriptServers: [TestServer] = TestServer.postgresFamily + TestServer.mysqlFamily + TestServer.sqlServerFamily

/// Runs on each server that is set; skipped when none is.
@Suite("Schema scripts on servers", .serialized, .enabled(if: !scriptServers.isEmpty))
struct SchemaScriptServerTests {
    private static let schemas = ["bd_script_one", "bd_script_two"]

    private func drop(_ schema: String, _ driver: DriverID) -> [String] {
        switch driver {
        case .postgres: ["DROP SCHEMA IF EXISTS \(schema) CASCADE"]
        case .sqlserver:
            ["big", "gone", "open_invoices"].map { "DROP VIEW IF EXISTS \(schema).\($0)" } + [
                "IF OBJECT_ID('\(schema).invoice_payment') IS NOT NULL ALTER TABLE \(schema).invoice DROP CONSTRAINT invoice_payment",
                "DROP TABLE IF EXISTS \(schema).payment, \(schema).invoice, \(schema).orders, \(schema).buyer, \(schema).legacy",
                "DROP SCHEMA IF EXISTS \(schema)",
            ]
        default: ["DROP DATABASE IF EXISTS \(schema)"]
        }
    }

    private func create(_ schema: String, _ driver: DriverID, isSource: Bool) -> [String] {
        let id = switch driver {
        case .postgres: "id serial PRIMARY KEY"
        case .sqlserver: "id int IDENTITY(1,1) PRIMARY KEY"
        default: "id int AUTO_INCREMENT PRIMARY KEY"
        }
        let common = ["CREATE \(driver == .mysql ? "DATABASE" : "SCHEMA") \(schema)"]
        let view = "CREATE VIEW \(schema).big AS SELECT id, total FROM \(schema).orders WHERE total > 10"
        guard isSource else {
            return common + [
                "CREATE TABLE \(schema).buyer (\(id), code varchar(20) NOT NULL DEFAULT 'none', size int NULL, points int NOT NULL DEFAULT 3, old int NULL)",
                """
                CREATE TABLE \(schema).orders (\(id), buyer int NULL, total int NULL DEFAULT 1,
                    CONSTRAINT orders_buyer FOREIGN KEY (buyer) REFERENCES \(schema).buyer (id))
                """,
                "CREATE INDEX orders_by_total ON \(schema).orders (total, buyer)", view,
                "CREATE TABLE \(schema).legacy (\(id), name varchar(20) NULL)", "CREATE INDEX legacy_name ON \(schema).legacy (name)",
                "CREATE VIEW \(schema).gone AS SELECT id FROM \(schema).legacy",
            ]
        }
        return common + [
            """
            CREATE TABLE \(schema).buyer (\(id), code varchar(20) NOT NULL DEFAULT 'none', size int NULL, points bigint NOT NULL DEFAULT 3,
                note varchar(30) NULL,
                CONSTRAINT buyer_code UNIQUE (code))
            """,
            """
            CREATE TABLE \(schema).orders (\(id), buyer int NULL, total bigint NOT NULL DEFAULT 2,
                CONSTRAINT orders_total CHECK (total > 0),
                CONSTRAINT orders_buyer FOREIGN KEY (buyer) REFERENCES \(schema).buyer (id) ON DELETE CASCADE)
            """,
            "CREATE INDEX orders_by_total ON \(schema).orders (total)", view,
            "CREATE TABLE \(schema).invoice (\(id), payment int NULL)", "CREATE TABLE \(schema).payment (\(id), invoice int NULL)",
            "ALTER TABLE \(schema).invoice ADD CONSTRAINT invoice_payment FOREIGN KEY (payment) REFERENCES \(schema).payment (id)",
            "ALTER TABLE \(schema).payment ADD CONSTRAINT payment_invoice FOREIGN KEY (invoice) REFERENCES \(schema).invoice (id)",
            "CREATE VIEW \(schema).open_invoices AS SELECT id FROM \(schema).invoice WHERE payment IS NULL",
        ]
    }

    /// One that is added, one that is another, that of a view that is made
    /// again for its table, and those of what is on one side only. On SQL
    /// Server the first is there and empty, which reads as none.
    private func comments(_ schema: String, _ driver: DriverID, isSource: Bool) -> [String] {
        let tables = isSource
            ? [("buyer", "Who buys"), ("orders", "Orders, it''s new"), ("invoice", "What is owed")]
            : [("orders", "Orders"), ("legacy", "Not used")] + (driver == .sqlserver ? [("buyer", "")] : [])
        let views = isSource ? [("big", "Large orders"), ("open_invoices", "Not paid")] : [("big", "Large"), ("gone", "Of legacy")]
        return tables.map { SchemaScriptRun.comment(on: "TABLE", $0.0, in: schema, $0.1, driver) }
            + (driver == .mysql ? [] : views).map { SchemaScriptRun.comment(on: "VIEW", $0.0, in: schema, $0.1, driver) }
    }

    private func generated(_ schema: String, _ driver: DriverID, times factor: Int) -> String {
        let column = driver == .sqlserver ? "scaled AS (size * \(factor))" : "scaled int GENERATED ALWAYS AS (size * \(factor)) STORED"
        return "ALTER TABLE \(schema).buyer ADD \(column)"
    }

    /// Every text that a table can hold, with a backslash and a quote.
    private func files(_ schema: String, isMariaDB: Bool) -> [String] {
        let table = """
            CREATE TABLE \(schema).files (id int PRIMARY KEY, path varchar(30) DEFAULT 'D:\\\\out' COMMENT 'C:\\\\import',
                code varchar(30) NOT NULL DEFAULT (concat('a\\\\b', 'it''s')),
                marked varchar(60) GENERATED ALWAYS AS (concat(path, '\\\\it''s')) STORED,
                CONSTRAINT files_code CHECK (code REGEXP '^\\\\D+$' AND code <> 'it''s'))
            """
        // MariaDB has no index on an expression
        // (https://mariadb.com/kb/en/create-index/).
        return [table] + (isMariaDB ? [] : ["CREATE INDEX files_marked ON \(schema).files ((concat(path, '\\\\it''s')))"])
    }

    /// The row that `files` takes with its defaults, and one its check
    /// refuses.
    private func rows(_ side: SchemaScriptRun.Side) async throws -> String? {
        let table = "\(side.schema ?? "").files"
        try await SchemaScriptRun.exec(["INSERT INTO \(table) (id) VALUES (1)"], on: side.session)
        for code in ["7", "it''s"] {
            await #expect(throws: (any Error).self, "\(code)") {
                for try await _ in side.session.connection.execute("INSERT INTO \(table) (id, code) VALUES (2, '\(code)')") {}
            }
        }
        return try await SchemaScriptRun.value("SELECT concat(code, '|', marked) FROM \(table)", on: side.session)
    }

    /// The same text gives the same comment and default to a session that
    /// takes a backslash for a plain character.
    private func backslashes(_ run: SchemaScriptRun, _ schema: String) async throws {
        let session = run.target.session
        try await SchemaScriptRun.exec(files(schema, isMariaDB: run.version.contains("MariaDB")), on: session)
        let row = try await rows(run.source)
        #expect(row == #"a\bit's|D:\out\it's"#)
        let script = try await run.script { builder in Set(builder.items.map(\.id).filter { $0.object.name == "files" }) }.script
        let mode = try await SchemaScriptRun.value("SELECT @@SESSION.sql_mode", on: session) ?? ""
        for own in [mode, "NO_BACKSLASH_ESCAPES,STRICT_TRANS_TABLES", "STRICT_TRANS_TABLES,NO_BACKSLASH_ESCAPES,NO_ZERO_DATE"] {
            try await SchemaScriptRun.exec(["SET SESSION sql_mode = '\(own)'"], on: session)
            let before = try await SchemaScriptRun.value("SELECT @@SESSION.sql_mode", on: session)
            // One that stops behind the first statements, as at an error.
            let whole = try StatementSplitter.split(script.text(of: script.statements), driver: .mysql).map(\.sql)
            try await SchemaScriptRun.exec(Array(whole.prefix(2)), on: session)
            try await SchemaScriptRun.exec(whole, on: session)
            let after = try await SchemaScriptRun.value("SELECT @@SESSION.sql_mode", on: session)
            #expect(after == before)
            try await SchemaScriptRun.exec(["SET SESSION sql_mode = '\(mode)'"], on: session)
            let left = try run.differences(try await run.snapshot(run.source), try await run.snapshot(run.target))
            #expect(!left.contains { $0.hasPrefix("files ") }, "\(own): \(left)")
            let comment = try await SchemaScriptRun.value(
                "SELECT COLUMN_COMMENT FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = '\(run.target.schema ?? "")' AND COLUMN_NAME = 'path'",
                on: session
            )
            #expect(comment == #"C:\import"#, "\(own)")
            let copied = try await rows(run.target)
            #expect(copied == row, "\(own)")
            try await SchemaScriptRun.exec(text: script.text(of: script.wayBack), .mysql, on: session)
        }
        try await SchemaScriptRun.exec(["DROP TABLE \(schema).files"], on: session)
    }

    @Test("Case 13: run on a copy, the script leaves no difference", arguments: scriptServers)
    func theScriptLeavesNoDifference(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        let isPostgres = TestServer.postgresFamily.contains { $0.label == server.label }
        let isSQLServer = TestServer.sqlServerFamily.contains { $0.label == server.label }
        let driver: DriverID = isPostgres ? .postgres : isSQLServer ? .sqlserver : .mysql
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: driver, name: "script", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let cleanUp = Self.schemas.flatMap { drop($0, driver) }
        do {
            var version = ""
            if driver == .mysql {
                for try await event in session.connection.execute("SELECT VERSION()") {
                    if case .rows(let rows) = event, case .text(let text)? = rows.first?.first { version = text }
                }
            }
            let (one, other) = (Self.schemas[0], Self.schemas[1])
            try await SchemaScriptRun.exec(cleanUp + create(one, driver, isSource: true) + create(other, driver, isSource: false), on: session)
            try await SchemaScriptRun.exec(comments(one, driver, isSource: true) + comments(other, driver, isSource: false), on: session)
            let run = SchemaScriptRun(
                source: .init(session: session, schema: one), target: .init(session: session, schema: other), driver: driver, version: version
            )
            try await run.thereAndBack()
            // The comments alone, which leave every table and view in place.
            let alone = try await run.script { Set($0.items.map(\.id).filter { $0.part == .comment }) }.script
            #expect(alone.left.isEmpty && alone.statements.count == (driver == .mysql ? 2 : 3), "\(alone.statements.map(\.sql))")
            #expect(alone.statements.allSatisfy { $0.notes.isEmpty })
            // The way back left none where the empty one was.
            try await SchemaScriptRun.exec(alone.statements.map(\.sql), on: session)
            let commented = try run.comparison(try await run.snapshot(run.source), try await run.snapshot(run.target))
            #expect(commented.entries.filter(\.hasOtherComment).isEmpty)

            if driver == .mysql { try await backslashes(run, one) }

            // What cannot be written is listed beside what can.
            try await SchemaScriptRun.exec([generated(one, driver, times: 2), generated(other, driver, times: 3)], on: session)
            let made = try await run.script { Set($0.items.map(\.id)) }
            #expect(Array(made.script.left.values) == [.generatedColumn], "\(made.script.left)")
            #expect(!made.script.isEmpty)
        } catch {
            Issue.record(error)
        }
        try? await SchemaScriptRun.exec(cleanUp, on: session)
        await manager.close(session.id)
    }
}
