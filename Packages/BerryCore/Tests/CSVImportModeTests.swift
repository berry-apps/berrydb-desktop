import BerryDriverKit
import BerryDriverLibSQL
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Importing into a table that has rows: which ones change, what the counts
/// say, and that a failed import changes none. The connection is taken for a
/// production one, where a statement that the one question does not cover
/// would be refused.
private struct ImportModeCheck {
    let session: Session
    let table: TableRef

    /// `id` is the primary key, `code` is unique, and `kept` is in no file.
    static func run(_ config: ConnectionConfig, options: String = "", _ body: (ImportModeCheck) async throws -> Void) async throws {
        let manager = ConnectionManager()
        let opened = try await manager.open(config)
        let session = Session(
            id: opened.id, profileID: opened.profileID, isProduction: true, config: opened.config,
            connection: opened.connection, capabilities: opened.capabilities, dialect: opened.dialect,
            driverDisplayName: opened.driverDisplayName, tunnel: opened.tunnel, recordHistory: false
        )
        // One that has to be quoted.
        let table = TableRef(name: "berry import \(UUID().uuidString.prefix(8).lowercased())")
        let check = ImportModeCheck(session: session, table: table)
        var failure: (any Error)?
        do {
            try await check.send("""
                CREATE TABLE \(check.name) (id INT NOT NULL PRIMARY KEY, code VARCHAR(20) NOT NULL UNIQUE, \
                v VARCHAR(20) NULL, kept VARCHAR(20) NULL)\(options)
                """)
            try await check.send("INSERT INTO \(check.name) VALUES (1, 'a', 'old1', 'keep1'), (2, 'b', 'old2', 'keep2')")
            try await body(check)
        } catch {
            failure = error
        }
        try? await check.send("DROP TABLE \(check.name)")
        await manager.close(session.id)
        if let failure { throw failure }
    }

    var name: String { session.dialect.qualifiedName(of: table) }

    /// Past the question, since this is not what is tested.
    func send(_ sql: String) async throws { for try await _ in session.connection.execute(sql) {} }

    func rows(_ sql: String) async throws -> [[String?]] {
        var rows: [[String?]] = []
        for try await event in session.connection.execute(sql) {
            if case .rows(let batch) = event { rows += batch.map { $0.map(\.displayString) } }
        }
        return rows
    }

    /// `id code v kept`, one text for each row.
    func stored() async throws -> [String] {
        try await rows("SELECT id, code, v, kept FROM \(name) ORDER BY id").map { row in
            row.map { $0 ?? "-" }.joined(separator: " ")
        }
    }

    static let before = ["1 a old1 keep1", "2 b old2 keep2"]

    /// Puts another table in the place of the first, with one unique index
    /// over `key` and a row for each of `codes`.
    func makeTable(code type: String, key: String, holding codes: [String]) async throws {
        try await send("DROP TABLE \(name)")
        try await send("CREATE TABLE \(name) (id INT, code \(type), v VARCHAR(20), kept VARCHAR(20))")
        try await send("CREATE UNIQUE INDEX \(session.dialect.quoteIdentifier("key of " + table.name)) ON \(name) (\(key))")
        for (index, code) in codes.enumerated() {
            try await send("INSERT INTO \(name) VALUES (\(index + 1), '\(code)', 'old', 'keep')")
        }
    }

    /// Imports lines of `id code v`, the first of them line 2, in batches of
    /// two rows, and expects to be asked once.
    func importing(
        _ lines: [String], _ mode: CSVImporter.Mode, stoppingAfter limit: Int = .max
    ) async throws -> CSVImporter.Result {
        let records = lines.enumerated().map { index, line in
            CSVParser.Record(line: index + 2, fields: line.split(separator: " ").map { $0 == "-" ? "" : String($0) })
        }
        let prompter = RecordingPrompter(.typeExpectedName)
        let mapping: [CSVImporter.ColumnMapping] = [
            .init(csvIndex: 0, tableColumn: "id", catalogType: "int"), .init(csvIndex: 1, tableColumn: "code"),
            .init(csvIndex: 2, tableColumn: "v"),
        ]
        let result = try await Task {
            try await CSVImporter.import(
                records: records, into: table, mapping: mapping, mode: mode, batchSize: 2, on: session, presenter: prompter,
                onProgress: { count in if count >= limit { withUnsafeCurrentTask { $0?.cancel() } } }
            )
        }.value
        #expect(prompter.prompts.count == 1)
        return result
    }

    private func expect(
        _ result: CSVImporter.Result, added: Int, updated: Int? = nil, skipped: Int? = nil, removed: Int? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let changes = CSVImporter.Changes(updated: updated, skipped: skipped, removed: removed)
        #expect(result == .init(insertedRows: added, failure: nil, changes: changes), sourceLocation: sourceLocation)
    }

    func updatesByKey() async throws {
        let file = ["2 b new2", "3 c new3", "4 d -"]
        expect(try await importing(file, .update(key: ["id"])), added: 2, updated: 1)
        let after = ["1 a old1 keep1", "2 b new2 keep2", "3 c new3 -", "4 d - -"]
        #expect(try await stored() == after)
        // The same file once more changes nothing.
        expect(try await importing(file, .update(key: ["id"])), added: 0, updated: 3)
        #expect(try await stored() == after)
        // By another key, the primary key is a column like any other.
        expect(try await importing(["9 a new1", "5 e new5"], .update(key: ["code"])), added: 1, updated: 1)
        #expect(try await stored() == ["2 b new2 keep2", "3 c new3 -", "4 d - -", "5 e new5 -", "9 a new1 keep1"])
    }

    func skipsByKey() async throws {
        expect(try await importing(["1 x new1", "3 c new3", "2 y new2"], .skip(key: ["id"])), added: 1, skipped: 2)
        #expect(try await stored() == Self.before + ["3 c new3 -"])
    }

    func replaces() async throws {
        expect(try await importing(["1 x new1", "7 y new7", "8 z -"], .replace), added: 3, removed: 2)
        #expect(try await stored() == ["1 x new1 -", "7 y new7 -", "8 z - -"])
    }

    /// Each of these is refused at a different step.
    func aFailedImportChangesNothing() async throws {
        // Found when the file is read for its keys, before the question.
        await #expect(throws: CSVImporter.MissingKeyValue(line: 3, column: "code")) {
            try await importing(["3 c new3", "4 - new4"], .update(key: ["code"]))
        }
        for mode in [CSVImporter.Mode.update(key: ["id"]), .skip(key: ["id"])] {
            let twice = try await importing(["3 c x", "4 d x", "5 e x", "3 f x"], mode)
            #expect(twice == .init(insertedRows: 0, failure: .init(line: 2, lastLine: 5, message: "", kind: .duplicateKey)))
            #expect(try await stored() == Self.before)
        }
        // Row 5 takes the code of row 1, and then row 2 does.
        let added = try await importing(["2 b x", "3 c x", "4 d x", "5 a x", "6 f x"], .update(key: ["id"]))
        #expect(added.failure?.line == 5)
        #expect(added.failure?.message.isEmpty == false)
        #expect(added.insertedRows == 0)
        #expect(try await stored() == Self.before)
        let updated = try await importing(["1 a x", "3 c x", "2 a x"], .update(key: ["id"]))
        #expect(updated.failure?.line == 4)
        #expect(try await stored() == Self.before)

        let replaced = try await importing(["1 x x", "2 y x", "3 x x"], .replace)
        #expect(replaced.failure?.line == 4)
        #expect(replaced.changes == nil)
        #expect(try await stored() == Self.before)
        for mode in [CSVImporter.Mode.update(key: ["id"]), .replace] {
            await #expect(throws: CancellationError.self) {
                try await importing(["1 x x", "2 y x", "3 z x"], mode, stoppingAfter: 2)
            }
            #expect(try await stored() == Self.before)
        }
    }

    /// The temporary table neither commits the user's transaction nor stays.
    func anOpenTransactionCanUndoTheImport() async throws {
        let transaction = await TransactionController(session: session)
        #expect(await transaction.begin(session: session))
        expect(try await importing(["2 b new2", "3 c new3"], .update(key: ["id"])), added: 1, updated: 1)
        #expect(try await stored().count == 3)
        #expect(await transaction.rollback(session: session))
        #expect(try await stored() == Self.before)
    }

    /// Deleting the rows reaches `child` and by way of it `grandchild`.
    func tellsWhatElseChanges() async throws {
        let suffix = String(table.name.suffix(8))
        if session.config.driver == .sqlite { try await send("PRAGMA foreign_keys = ON") }
        let child = "berry_child_\(suffix)", grandchild = "berry_grand_\(suffix)", cleared = "berry_clear_\(suffix)"
        try await send("CREATE TABLE \(child) (id INT NOT NULL PRIMARY KEY, up INT NULL, FOREIGN KEY (up) REFERENCES \(name) (id) ON DELETE CASCADE)")
        try await send("CREATE TABLE \(grandchild) (id INT NOT NULL PRIMARY KEY, up INT NULL, FOREIGN KEY (up) REFERENCES \(child) (id) ON DELETE CASCADE)")
        try await send("CREATE TABLE \(cleared) (id INT NOT NULL PRIMARY KEY, up INT NULL, FOREIGN KEY (up) REFERENCES \(name) (id) ON DELETE SET NULL)")
        let catalog = SchemaCatalog(session: session)
        var failure: (any Error)?
        do {
            let object = try #require(try await catalog.objects().first { $0.name == table.name })
            #expect(try await catalog.uniqueKeys(of: object.ref)?.map(\.columns) == [["id"], ["code"]])
            let found = try #require(try await catalog.dependents(of: object.ref))
            #expect(Set(found.map { "\($0.table.name) \($0.effect)" }) == [
                "\(child) deletesRows", "\(grandchild) deletesRows", "\(cleared) clearsReference",
            ])
            try await send("INSERT INTO \(child) VALUES (10, 1)")
            #expect(try await importing(["7 y new7"], .replace).changes?.removed == 2)
            #expect(try await rows("SELECT id FROM \(child)").isEmpty)
        } catch {
            failure = error
        }
        for name in [cleared, grandchild, child] { try? await send("DROP TABLE \(name)") }
        if let failure { throw failure }
    }

    /// The rows that are there can be updated by a key that the server gives
    /// out, and a new one is refused without blaming a line. `type` is that of
    /// the key.
    func updatesByAGeneratedKey(_ type: String) async throws {
        try await send("DROP TABLE \(name)")
        try await send("CREATE TABLE \(name) (id \(type) PRIMARY KEY, code VARCHAR(20), v VARCHAR(20), kept VARCHAR(20))")
        try await send("INSERT INTO \(name) (code, v, kept) VALUES ('a', 'old1', 'keep1')")
        #expect(try await importing(["1 b new1"], .update(key: ["id"])).changes?.updated == 1)
        await #expect(throws: DriverError.self) { try await importing(["1 c new2", "7 d new7"], .update(key: ["id"])) }
        #expect(try await stored() == ["1 b new1 keep1"])
    }

    static func all(_ config: ConnectionConfig, options: String = "") async throws {
        try await run(config, options: options) { try await $0.updatesByKey() }
        try await run(config, options: options) { try await $0.skipsByKey() }
        try await run(config, options: options) { try await $0.replaces() }
        try await run(config, options: options) { try await $0.aFailedImportChangesNothing() }
        try await run(config, options: options) { try await $0.anOpenTransactionCanUndoTheImport() }
        try await run(config, options: options) { try await $0.tellsWhatElseChanges() }
    }
}

@Suite("CSV import over existing rows, SQLite")
struct SQLiteCSVImportModeTests {
    init() { DriverRegistry.register(SQLiteDriver.self) }

    @Test func rowsChangeAsAskedOrNotAtAll() async throws {
        try await ImportModeCheck.all(.sqlite(path: ":memory:"))
    }

    /// `A` and `a` are one key to this column, and the temporary table is not
    /// told so by the server.
    @Test func keysAreComparedAsTheTableDoes() async throws {
        try await ImportModeCheck.run(.sqlite(path: ":memory:")) { check in
            try await check.send("DROP TABLE \(check.name)")
            try await check.send("CREATE TABLE \(check.name) (id INT, code TEXT COLLATE NOCASE UNIQUE, v TEXT, kept TEXT)")
            try await check.send("INSERT INTO \(check.name) VALUES (1, 'a', 'old1', 'keep1')")
            let twice = try await check.importing(["3 b x", "4 B x"], .skip(key: ["code"]))
            #expect(twice.failure?.kind == .duplicateKey)
            let updated = try await check.importing(["1 A new1"], .update(key: ["code"]))
            #expect(updated.changes?.updated == 1)
            #expect(try await check.stored() == ["1 a new1 keep1"])
        }
    }

    /// The index takes `A` and `a` for one key, although the column does not.
    @Test func aKeyIsComparedAsItsIndexDoes() async throws {
        for mode in [CSVImporter.Mode.update(key: ["code"]), .skip(key: ["code"])] {
            try await ImportModeCheck.run(.sqlite(path: ":memory:")) { check in
                try await check.makeTable(code: "TEXT", key: "code COLLATE NOCASE", holding: ["a"])
                // Another index does not decide how this key is compared.
                try await check.send("CREATE UNIQUE INDEX lowered ON \(check.name) (code, lower(v))")
                let twice = try await check.importing(["3 b x", "4 B x"], mode)
                #expect(twice.failure?.kind == .duplicateKey)
                let result = try await check.importing(["1 A new1"], mode)
                #expect(result.failure == nil)
                #expect(result.insertedRows == 0)
                #expect(try await check.stored() == (mode == .skip(key: ["code"]) ? ["1 a old keep"] : ["1 a new1 keep"]))
            }
        }
    }

    /// The index keeps `A` and `a` apart, although the column takes them for
    /// one. A row with the other key is not the one of the file.
    @Test func aRowWithAnotherKeyIsLeftAlone() async throws {
        for other in ["CREATE INDEX plain ON", "CREATE UNIQUE INDEX pair ON"] {
            try await ImportModeCheck.run(.sqlite(path: ":memory:")) { check in
                try await check.makeTable(code: "TEXT COLLATE NOCASE", key: "code COLLATE BINARY", holding: ["a", "A"])
                // Another index does not decide how this key is compared.
                try await check.send("\(other) \(check.name) (code, id)")
                let updated = try await check.importing(["2 A new2"], .update(key: ["code"]))
                #expect(updated.changes == .init(updated: 1))
                #expect(try await check.stored() == ["1 a old keep", "2 A new2 keep"])
                try await check.send("DELETE FROM \(check.name) WHERE id = 2")
                let skipped = try await check.importing(["2 A new2"], .skip(key: ["code"]))
                #expect(skipped.insertedRows == 1)
                #expect(skipped.changes == .init(skipped: 0))
            }
        }
    }

    /// SQLite keeps the name of a collation as it was written.
    @Test func theStrictestIndexDecidesHoweverItIsWritten() async throws {
        try await ImportModeCheck.run(.sqlite(path: ":memory:")) { check in
            try await check.makeTable(code: "TEXT", key: "code COLLATE binary", holding: ["a"])
            try await check.send("CREATE UNIQUE INDEX a_loose_one ON \(check.name) (code COLLATE NOCASE)")
            let twice = try await check.importing(["3 b x", "4 B x"], .update(key: ["code"]))
            #expect(twice.failure != nil)
            #expect(twice.failure?.kind != .duplicateKey)
            #expect(try await check.stored() == ["1 a old keep"])
        }
    }

    @Test func equallyStrictIndexesAreTakenByName() {
        let rows: [[BerryValue]] = ["d", "b", "a", "c"].map { name in
            [.text(name), .text("code"), .text("\"coll_\(name)\""), .int(0)]
        }
        #expect(CSVImportStaging.indexCollations(over: ["code"], from: rows) == ["code": "\"coll_a\""])
        let exact: [BerryValue] = [.text("z"), .text("code"), .text("\"BINARY\""), .int(1)]
        #expect(CSVImportStaging.indexCollations(over: ["code"], from: rows + [exact]) == ["code": "\"BINARY\""])
    }

    /// No line of the file is to blame for a statement that is refused
    /// whatever the rows are.
    @Test func aRefusalThatNoRowCausedNamesNoLine() async throws {
        try await ImportModeCheck.run(.sqlite(path: ":memory:")) { check in
            try await check.send("DROP TABLE \(check.name)")
            try await check.send("CREATE TABLE \(check.name) (id INT PRIMARY KEY, code TEXT, v TEXT AS (code || 'x'), kept TEXT)")
            try await check.send("INSERT INTO \(check.name) (id, code) VALUES (1, 'a')")
            for line in ["1 b x", "2 b x"] {
                let error = await #expect(throws: DriverError.self) { try await check.importing([line], .update(key: ["id"])) }
                #expect(error?.localizedDescription.contains("generated column") == true)
            }
            #expect(try await check.stored() == ["1 a ax -"])
        }
    }

    /// A trigger that ignores a row is no error, and the counts say so.
    @Test func rowsThatATriggerLeavesOutAreCounted() async throws {
        try await ImportModeCheck.run(.sqlite(path: ":memory:")) { check in
            try await check.send(
                "CREATE TRIGGER t BEFORE INSERT ON \(check.name) WHEN NEW.id = 4 BEGIN SELECT RAISE(IGNORE); END"
            )
            let result = try await check.importing(["1 a x", "3 c x", "4 d x"], .skip(key: ["id"]))
            #expect(result.insertedRows == 1)
            #expect(result.changes == .init(skipped: 1, leftOut: 1))
        }
    }

    /// Without `PRAGMA foreign_keys` a key deletes nothing.
    @Test func keysThatAreOffChangeNothingElse() async throws {
        try await ImportModeCheck.run(.sqlite(path: ":memory:")) { check in
            try await check.send("CREATE TABLE child (id INT, up INT REFERENCES \(check.name) (id) ON DELETE CASCADE)")
            for (state, count) in [("OFF", 0), ("ON", 1)] {
                try await check.send("PRAGMA foreign_keys = \(state)")
                #expect(try await SchemaCatalog(session: check.session).dependents(of: check.table)?.count == count)
            }
        }
    }
}

@Suite("CSV import over existing rows, PostgreSQL", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresCSVImportModeTests {
    @Test(arguments: TestServer.postgresFamily)
    func rowsChangeAsAskedOrNotAtAll(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        try await ImportModeCheck.all(GridFilterCheck.config(.postgres, server))
    }

    /// Why the rows are not written with `ON CONFLICT`: the row to update is
    /// there, and still the missing value of `code` is refused.
    @Test(arguments: TestServer.postgresFamily)
    func aColumnThatTheFileLacksKeepsItsValue(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        try await ImportModeCheck.run(GridFilterCheck.config(.postgres, server)) { check in
            await #expect(throws: DriverError.self) {
                try await check.send(
                    "INSERT INTO \(check.name) (id, v) VALUES (1, 'x') ON CONFLICT (id) DO UPDATE SET v = EXCLUDED.v"
                )
            }
            let result = try await CSVImporter.import(
                records: [CSVParser.Record(line: 2, fields: ["1", "x"])], into: check.table,
                mapping: [.init(csvIndex: 0, tableColumn: "id", catalogType: "integer"), .init(csvIndex: 1, tableColumn: "v")],
                mode: .update(key: ["id"]), on: check.session, presenter: RecordingPrompter(.typeExpectedName)
            )
            #expect(result.changes?.updated == 1)
            #expect(try await check.stored().first == "1 a x keep1")
        }
    }
}

extension PostgresCSVImportModeTests {
    @Test(arguments: TestServer.postgresFamily)
    func rowsAreUpdatedByAnIdentityColumn(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        try await ImportModeCheck.run(GridFilterCheck.config(.postgres, server)) {
            try await $0.updatesByAGeneratedKey("INT GENERATED ALWAYS AS IDENTITY")
        }
    }

    /// As on SQLite, where the collation of an index and that of its column
    /// differ.
    @Test(arguments: TestServer.postgresFamily)
    func aKeyIsComparedAsItsIndexDoes(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        try await ImportModeCheck.run(GridFilterCheck.config(.postgres, server)) { check in
            let loose = check.session.dialect.quoteIdentifier("loose " + check.table.name)
            try await check.send("CREATE COLLATION \(loose) (provider = icu, locale = 'und-u-ks-level2', deterministic = false)")

            try await check.makeTable(code: "TEXT", key: "code COLLATE \(loose)", holding: ["a"])
            #expect(try await check.importing(["3 b x", "4 B x"], .skip(key: ["code"])).failure?.kind == .duplicateKey)
            #expect(try await check.importing(["1 A new1"], .update(key: ["code"])).changes == .init(updated: 1))
            #expect(try await check.stored() == ["1 a new1 keep"])

            try await check.makeTable(code: "TEXT COLLATE \(loose)", key: "code COLLATE \"C\"", holding: ["a", "A"])
            #expect(try await check.importing(["2 A new2"], .update(key: ["code"])).changes == .init(updated: 1))
            #expect(try await check.stored() == ["1 a old keep", "2 A new2 keep"])

            try await check.send("DROP TABLE \(check.name)")
            try await check.send("DROP COLLATION \(loose)")
        }
    }
}

@Suite("CSV import over existing rows, MySQL and MariaDB", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLCSVImportModeTests {
    @Test(arguments: TestServer.mysqlFamily)
    func rowsChangeAsAskedOrNotAtAll(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        try await ImportModeCheck.all(GridFilterCheck.config(.mysql, server))
    }

    /// Its rows would be gone after a failure.
    @Test(arguments: TestServer.mysqlFamily)
    func aTableWithoutTransactionsIsLeftAlone(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        try await ImportModeCheck.run(GridFilterCheck.config(.mysql, server), options: " ENGINE = MyISAM") { check in
            for mode in [CSVImporter.Mode.replace, .update(key: ["id"])] {
                await #expect(throws: CSVImporter.ModeNeedsTransactions.self) { try await check.importing(["1 a x"], mode) }
            }
            let stored = try await check.stored()
            #expect(stored == ImportModeCheck.before)
        }
    }
}

@Suite("CSV import over existing rows, SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerCSVImportModeTests {
    @Test(arguments: TestServer.sqlServerFamily)
    func rowsChangeAsAskedOrNotAtAll(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        try await ImportModeCheck.all(GridFilterCheck.config(.sqlserver, server))
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func rowsAreUpdatedByAnIdentityColumn(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        try await ImportModeCheck.run(GridFilterCheck.config(.sqlserver, server)) {
            try await $0.updatesByAGeneratedKey("INT IDENTITY")
        }
    }
}

@Suite("CSV import over existing rows, libSQL", .enabled(if: LibSQLTestServer.libsql != nil), .oneAtATimeOnLibSQL)
struct LibSQLCSVImportModeTests {
    @Test func rowsChangeAsAskedOrNotAtAll() async throws {
        DriverRegistry.register(LibSQLDriver.self)
        let server = try #require(LibSQLTestServer.libsql)
        try await ImportModeCheck.all(.libsql(
            host: "http://\(server.host):\(server.port)", port: server.port, authToken: server.authToken, tlsMode: .disable
        ))
    }
}

@Suite("CSV import over existing rows, answers of the server")
struct RecordedCSVImportModeTests {
    /// Imports one row by `mode`, with a transaction of the user's open when
    /// `isJoining`.
    private func importing(
        _ mode: CSVImporter.Mode, isJoining: Bool = false, _ replies: [RecordedConnection.Reply]
    ) async throws -> CSVImporter.Result {
        let state: [RecordedConnection.Reply] = isJoining ? [] : [.noTransactionIsOpen(.postgres)]
        let session = Session(
            id: UUID(), profileID: UUID(), isProduction: false, config: ConnectionConfig(driver: .postgres, name: "Shop"),
            connection: RecordedConnection(matching: .contains, replies: state + replies),
            capabilities: Capabilities(transactions: true), dialect: PostgresDialect(), driverDisplayName: "Recorded",
            tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        return try await CSVImporter.import(
            records: [CSVParser.Record(line: 2, fields: ["1", "x"])], into: TableRef(name: "t"),
            mapping: [.init(csvIndex: 0, tableColumn: "id"), .init(csvIndex: 1, tableColumn: "v")],
            mode: mode, on: session, presenter: RecordingPrompter(.typeExpectedName)
        )
    }

    private func update(_ replies: [RecordedConnection.Reply]) async throws -> CSVImporter.Result {
        try await importing(.update(key: ["id"]), replies)
    }

    private static let noneKnown = RecordedConnection.Reply.rows("SELECT COUNT(*)", columns: ["n"], rows: [[.int(0)]])

    /// The COMMIT was not sent, so nothing of it can have been saved.
    @Test func aConnectionLostBeforeTheCommitSavedNothing() async throws {
        let result = try await update([
            Self.noneKnown, .fails(#"ORDER BY "berrydb_line""#, with: DriverError.connectionLost("gone")),
            .fails("ROLLBACK", with: DriverError.notConnected),
        ])
        #expect(result.failure?.cause == .failed)
        #expect(result.failure?.line == nil)
    }

    private static let lost = DriverError.connectionLost("gone")
    /// Nothing reaches the server any more, the ROLLBACK neither.
    private static let noRollback = RecordedConnection.Reply.fails("ROLLBACK", with: DriverError.notConnected)

    /// The server undoes the DELETE, and the user has to be told so.
    @Test func aConnectionLostWhileTheRowsAreDeletedSavedNothing() async throws {
        let result = try await importing(.replace, [.fails("DELETE FROM", with: Self.lost), Self.noRollback])
        #expect(result.insertedRows == 0)
        #expect(result.changes == nil)
        #expect(result.failure?.cause == .failed)
        #expect(result.failure?.line == nil)
        #expect(result.failure?.kind == .reported)
    }

    /// What the user had changed before the import is gone too, wherever the
    /// import was.
    @Test(arguments: [
        (CSVImporter.Mode.replace, "DELETE FROM"), (.replace, "INSERT INTO"), (.add, "INSERT INTO"), (.add, "RELEASE"),
        (.update(key: ["id"]), #"ORDER BY "berrydb_line""#),
    ] as [(CSVImporter.Mode, String)])
    func aConnectionLostInsideAnOpenTransactionEndsIt(mode: CSVImporter.Mode, statement: String) async throws {
        let replies = [Self.noneKnown, .fails(statement, with: Self.lost), Self.noRollback]
        let result = try await importing(mode, isJoining: true, replies)
        #expect(result.insertedRows == 0)
        #expect(result.failure?.cause == .failed)
        #expect(result.failure?.kind == .endedOpenTransaction)
    }

    @Test func anUnreadableAnswerAboutDuplicatesStopsTheImport() async throws {
        await #expect(throws: DriverError.self) {
            try await update([.rows("HAVING", columns: ["a", "b"], rows: [[.text("2"), .text("3")]]), Self.noneKnown])
        }
    }
}

@Suite("Approval of a CSV import over existing rows")
struct CSVImportModeApprovalTests {
    private static let holdsTwo = RecordedConnection.Reply.rows("SELECT COUNT(*)", columns: ["n"], rows: [[.int(2)]])

    private func authorize(
        _ mode: CSVImporter.Mode, isProduction: Bool = false, protection: ConnectionProtection? = nil,
        replies: [RecordedConnection.Reply] = [holdsTwo], _ prompter: RecordingPrompter
    ) async throws -> (WriteAuthorization?, Session) {
        let session = Session(
            id: UUID(), profileID: UUID(), isProduction: isProduction, protection: protection,
            config: ConnectionConfig(driver: .postgres, name: "Shop", database: "shop"),
            connection: RecordedConnection(matching: .contains, replies: replies),
            capabilities: Capabilities(transactions: true), dialect: PostgresDialect(), driverDisplayName: "Recorded",
            tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let authorization = try await QueryService.authorizeRowImport(
            from: .init(name: "people.csv"), rowCount: 5, into: TableRef(name: "people"), mode: mode, on: session,
            presenter: prompter
        )
        return (authorization, session)
    }

    @Test(arguments: [true, false])
    func replacingIsAskedAboutOnEveryConnection(isProduction: Bool) async throws {
        let prompter = RecordingPrompter(.typeExpectedName)
        let (authorization, _) = try await authorize(.replace, isProduction: isProduction, prompter)
        #expect(authorization != nil)
        let prompt = try #require(prompter.prompts.first)
        #expect(prompter.prompts.count == 1)
        #expect(prompt.level == (isProduction
            ? .typedConfirm(objectName: "shop", reason: .importOnProduction(table: "people"))
            : .confirm(.replaceRows(table: "people"))))
        guard case .rowImport(let rows)? = prompt.estimate else {
            Issue.record("expected the rows, got \(String(describing: prompt.estimate))")
            return
        }
        #expect(rows.mode == .replace)
        #expect(rows.removal?.rowCount == 2)
    }

    @Test func aDeclinedReplacementIsNotApproved() async throws {
        #expect(try await authorize(.replace, isProduction: false, RecordingPrompter(.decline)).0 == nil)
    }

    @Test func aTableThatCannotBeCountedIsTakenForOneWithRows() async throws {
        let prompter = RecordingPrompter(.typeExpectedName)
        _ = try await authorize(.replace, isProduction: false, replies: [.fails("SELECT COUNT(*)")], prompter)
        #expect(prompter.prompts.map(\.level) == [.confirm(.replaceRows(table: "people"))])
    }

    /// The count sees what the user's transaction wrote, so it runs inside it.
    @Test func aSlowCountDoesNotHoldTheImport() async throws {
        let held = HeldStatement("SELECT COUNT(*)")
        let connection = RecordedConnection(matching: .contains, replies: [Self.holdsTwo], hold: held.hold)
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .postgres, name: "Shop"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: PostgresDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let sent = [
            "SAVEPOINT berrydb_apply_1", #"SELECT COUNT(*) FROM "people""#, "ROLLBACK TO SAVEPOINT berrydb_apply_1",
            "RELEASE SAVEPOINT berrydb_apply_1",
        ]
        let table = TableRef(name: "people")
        let slow = try await within { try await QueryService.count(of: table, on: session, within: .milliseconds(20)) }
        #expect(slow == nil)
        #expect(connection.statements == sent)
        #expect(connection.cancelRequests == 0)

        // A person who leaves the import is no limit.
        let left = Task { try await QueryService.count(of: table, on: session, within: .seconds(600)) }
        try await until { connection.statements.filter { $0.contains("COUNT") }.count == 2 }
        left.cancel()
        await #expect(throws: (any Error).self) { try await left.value }

        held.release()
        let counted = try await QueryService.count(of: table, on: session, within: .seconds(600))
        #expect(counted == 2)
    }

    /// Where the user's transaction would be lost with a count that is
    /// stopped, the count is waited for.
    @Test(arguments: [DriverID.sqlserver, .libsql], [true, false])
    func aCountThatHoldsTheTransactionIsWaitedFor(driver: DriverID, isBound: Bool) async throws {
        let held = HeldStatement("SELECT COUNT(*)")
        let (connection, session) = await Self.inTransaction(driver, isBound: isBound, replies: [Self.holdsTwo], hold: held.hold)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let counting = Task { try await QueryService.count(of: TableRef(name: "people"), on: session, within: .milliseconds(20)) }
        if isBound {
            try await until { connection.statements.contains { $0.contains("SELECT COUNT(*)") } }
            try await Task.sleep(nanoseconds: 100_000_000)
            held.release()
        }
        let counted = try await within { try await counting.value }
        #expect(counted == (isBound ? 2 : nil))
        #expect(connection.cancelRequests == 0)
    }

    /// A refused count leaves the transaction open. One that lost it is no
    /// number that is merely not known.
    @Test(arguments: [true, false])
    func aCountThatLostTheTransactionIsReported(isLost: Bool) async throws {
        let held = HeldStatement("SELECT COUNT(*)")
        let failure = DriverError.queryFailed(message: "The transaction was rolled back", code: nil)
        let (connection, session) = await Self.inTransaction(
            .libsql, isBound: true, replies: [.fails("SELECT COUNT(*)", with: failure)], hold: held.hold
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let counting = Task { try await QueryService.count(of: TableRef(name: "people"), on: session, within: .seconds(600)) }
        try await until { connection.statements.contains { $0.contains("SELECT COUNT(*)") } }
        if isLost { await connection.reportTransactionLossOnStop(false) }
        held.release()
        if isLost {
            await #expect(throws: DriverError.self) { try await within { try await counting.value } }
        } else {
            let counted = try await within { try await counting.value }
            #expect(counted == nil)
        }
    }

    /// A session with an open transaction, which a stop loses when `isBound`.
    private static func inTransaction(
        _ driver: DriverID, isBound: Bool, replies: [RecordedConnection.Reply], hold: @escaping @Sendable (String) async -> Void
    ) async -> (RecordedConnection, Session) {
        let isWhole = RecordedConnection.Reply.rows("XACT_STATE", columns: ["s"], rows: [[.int(1)]])
        let connection = RecordedConnection(matching: .contains, replies: replies + [isWhole], hold: hold)
        await connection.reportServerTransactionState(.open)
        await connection.reportTransactionLossOnStop(isBound)
        return (connection, Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: driver, name: "Shop"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: driver.testDialect,
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        ))
    }

    @Test func updatingIsAskedAboutOnProductionOnly() async throws {
        let mode = CSVImporter.Mode.update(key: ["id"])
        for (isProduction, count) in [(true, 1), (false, 0)] {
            let prompter = RecordingPrompter(.typeExpectedName)
            #expect(try await authorize(mode, isProduction: isProduction, prompter).0 != nil)
            #expect(prompter.prompts.count == count)
        }
    }

    @Test(arguments: [
        (.never, nil, nil),
        (.destructive, nil, .confirm(.replaceRows(table: "people"))),
        (.everyWrite, .confirm(.importRows(table: "people")), .confirm(.replaceRows(table: "people"))),
    ] as [(WriteConfirmation, DangerLevel?, DangerLevel?)])
    func theLevelOfTheConnectionCounts(level: WriteConfirmation, update: DangerLevel?, replacement: DangerLevel?) async throws {
        let modes: [(CSVImporter.Mode, DangerLevel?)] = [(.update(key: ["id"]), update), (.replace, replacement)]
        for (mode, expected) in modes {
            let prompter = RecordingPrompter(.typeExpectedName)
            let protection = ConnectionProtection(confirmation: level)
            let (authorization, _) = try await authorize(mode, protection: protection, prompter)
            #expect(authorization != nil)
            #expect(prompter.prompts.map(\.level) == [expected].compactMap { $0 })
        }
    }

    @Test(arguments: [CSVImporter.Mode.update(key: ["id"]), .skip(key: ["id"]), .replace])
    func aReadOnlyConnectionRefusesWithoutAQuestion(mode: CSVImporter.Mode) async throws {
        for label in [EnvironmentLabel.production, nil] {
            let prompter = RecordingPrompter(.typeExpectedName)
            let protection = ConnectionProtection(label: label, confirmation: .everyWrite, isReadOnly: true)
            let (authorization, _) = try await authorize(mode, protection: protection, prompter)
            #expect(authorization == nil)
            #expect(prompter.prompts.isEmpty)
        }
    }

    /// Off production each of these would be asked about on its own, in the
    /// middle of the transaction. One that only adds rows covers none.
    @Test(arguments: [true, false])
    func oneAnswerCoversTheStatements(isProduction: Bool) async throws {
        for (mode, isCovered) in [(CSVImporter.Mode.replace, true), (.skip(key: ["id"]), true), (.add, isProduction)] {
            let (approved, session) = try await authorize(mode, isProduction: isProduction, RecordingPrompter(.typeExpectedName))
            let authorization = try #require(approved)
            let policy = QueryService.policy(for: session)
            for sql in ["DELETE FROM people", "UPDATE people SET a = 1"] {
                let operations = DangerGuard.classify(sql, driver: .postgres)
                let level = ProtectionGate.level(for: [operations], policy: policy, target: WriteTarget(session: session))
                #expect(level != .safe)
                let covers = authorization.covers(sql, operations: operations, sessionID: session.id, policy: policy)
                #expect(covers == isCovered, "\(sql)")
            }
            authorization.finish()
            let wipe = DangerGuard.classify("DELETE FROM people", driver: .postgres)
            #expect(!authorization.covers("DELETE FROM people", operations: wipe, sessionID: session.id, policy: policy))
        }
    }
}
