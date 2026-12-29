import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryDriverLibSQL

/// A file as the Import CSV tab reads it.
private func withFile<Value>(_ text: String, _ body: (CSVFile) async throws -> Value) async throws -> Value {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("berry-\(UUID().uuidString).csv")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(text.utf8).write(to: url)
    return try await body(try CSVFile(contentsOf: url))
}

@Suite("Types of a new table from a CSV file")
struct CSVColumnProfileTests {
    private func profile(_ values: [String]) async throws -> CSVColumnProfile {
        try await withFile("a,b\n" + values.map { "\"\($0)\",x\n" }.joined()) { file in
            try CSVColumnProfile.all(
                of: file.rows(hasHeader: true, removesFormulaProtection: false), columnCount: 2, nullMarker: #"\N"#
            )[0]
        }
    }

    @Test(arguments: [
        (["1", "-20", "9223372036854775807"], CSVValueKind.wholeNumber, "bigint"),
        (["1", "2.50"], .decimal, "numeric"),
        // More than a double keeps.
        (["12345678901234567890.123"], .decimal, "numeric"),
        (["9223372036854775808"], .decimal, "numeric"),
        (["true", "FALSE"], .trueOrFalse, "boolean"),
        (["2026-02-28", "2024-02-29"], .date, "date"),
        (["08:05", "23:59:59.123456"], .time, "time"),
        (["2026-01-31 08:05", "2026-01-31T08:05:00"], .dateTime, "timestamp"),
        (["2026-01-31T08:05:00Z", "2026-01-31 08:05:00+07:00"], .instant, "timestamptz"),
        ([#"\N"#, "", "5"], .wholeNumber, "bigint"),
        // Each of these would come back as something else.
        (["00123"], .text, "text"), (["1", "007"], .text, "text"), (["+84901234567"], .text, "text"), (["-0"], .text, "text"),
        (["1,5"], .text, "text"), (["1.000,00"], .text, "text"), (["12e5"], .text, "text"), ([" 5"], .text, "text"),
        (["31/01/2026"], .text, "text"), (["2026-02-29"], .text, "text"), (["0001-01-01"], .text, "text"),
        (["24:00"], .text, "text"), (["2026-01-31T08:05"], .text, "text"), (["2026-01-31 08:05:00.1234567"], .text, "text"),
        (["1", "x"], .text, "text"), (["2026-01-31", "5"], .text, "text"), (["yes", "no"], .text, "text"), (["NaN"], .text, "text"),
        ([""], .text, "text"), ([], .text, "text"),
    ] as [([String], CSVValueKind, String)])
    func theTypeKeepsEveryValue(values: [String], kind: CSVValueKind, type: String) async throws {
        let found = try await profile(values)
        #expect(found.likelyKind(on: .postgres) == kind)
        #expect(found.type(for: kind, on: .postgres, isKey: false) == type)
    }

    /// `1.1` and `1.10` are two versions, and one number. An amount has the
    /// same count of digits behind the point as the others, or no zeros there.
    @Test(arguments: [
        (["1.9", "1.10"], false), (["1.1", "1.10"], false), (["2.0", "2.0.1"], false), (["1", "1.0"], false), (["0", "0.00"], false),
        (["1.10", "2", "1.1"], false), (["1."], false), ([".5"], false), (["1.5", "+1.5"], false), (["1e5", "100000"], false),
        (["1.50", "2.25", "10.00"], true), (["12.50", "3"], true), (["-0.5", "12.25", "3"], true), (["1.10", "1.10"], true),
    ] as [([String], Bool)])
    func numbersThatCanBeVersionsStayText(values: [String], areNumbers: Bool) async throws {
        let found = try await profile(values)
        for driver in [DriverID.postgres, .mysql, .sqlserver, .sqlite, .libsql] {
            let isLite = driver == .sqlite || driver == .libsql
            let number: CSVValueKind = isLite ? .floating : .decimal
            #expect(found.likelyKind(on: driver) == (areNumbers ? number : .text), "\(values) on \(driver)")
        }
    }

    /// The last row counts as much as the first.
    @Test func aLateValueDecides() async throws {
        let values = (1...5_000).map(String.init) + ["n/a", "?"]
        let found = try await profile(values)
        #expect(found.likelyKind(on: .postgres) == .text)
        #expect(found.misfits[.wholeNumber] == .init(line: 5_002, value: "n/a"))
        #expect(found.misfits[.text] == nil)
    }

    @Test func anEngineIsGivenOnlyWhatItKeeps() async throws {
        let decimals = try await profile(["12.345", "1234567.1"])
        #expect(decimals.type(for: .decimal, on: .mysql, isKey: false) == "decimal(19,3)")
        #expect(decimals.likelyKind(on: .sqlite) == .floating)
        #expect(decimals.type(for: .floating, on: .sqlite, isKey: false) == "REAL")
        // SQLite has only floating point numbers for these.
        #expect(try await profile(["0.12345678901234567"]).likelyKind(on: .sqlite) == .text)
        // The digits before and behind the point do not fit together.
        let wide = try await profile([String(repeating: "9", count: 30), "0." + String(repeating: "1", count: 10)])
        #expect(wide.misfits[.decimal]?.line == 3)
        #expect(wide.likelyKind(on: .sqlserver) == .text)
        #expect(try await profile(["2026-01-31T08:05:00Z"]).likelyKind(on: .mysql) == .text)
    }

    /// As the database holds them, some letters would be refused or stored as
    /// `?`. What takes every letter keeps the collation of the database.
    @Test func aTextOnMySQLTakesEveryLetter() async throws {
        let plain = try await profile(["a"]), letters = try await profile(["a", "Ấn 👍"])
        func declared(_ profile: CSVColumnProfile, _ characterSet: String?, isKey: Bool = false) -> String? {
            profile.declaration(for: .text, on: .mysql, isKey: isKey, characterSet: characterSet)
        }
        #expect(declared(letters, "utf8mb4") == "text")
        #expect(declared(letters, nil) == "text CHARACTER SET utf8mb4")
        #expect(declared(plain, nil) == "text")
        for narrow in ["latin1", "utf8mb3", "utf8"] {
            #expect(declared(plain, narrow) == "text CHARACTER SET utf8mb4", "\(narrow)")
        }
        #expect(declared(plain, "latin1", isKey: true) == "varchar(191) CHARACTER SET utf8mb4")
        let number = try await profile(["5"])
        #expect(number.declaration(for: .wholeNumber, on: .mysql, isKey: false, characterSet: "latin1") == "bigint")
        #expect(letters.declaration(for: .text, on: .postgres, isKey: false, characterSet: nil) == "text")
    }

    @Test func aTextHasRoomForTheLongest() async throws {
        let long = try await profile(["a", String(repeating: "ấ", count: 5_000)])
        #expect(long.type(for: .text, on: .sqlserver, isKey: false) == "nvarchar(max)")
        #expect(long.type(for: .text, on: .mysql, isKey: false) == "text")
        #expect(long.tooLongForKey(on: .sqlserver)?.line == 3)
        #expect(long.tooLongForKey(on: .postgres) == nil)
        let short = try await profile(["a"])
        #expect(short.type(for: .text, on: .sqlserver, isKey: false) == "nvarchar(4000)")
        #expect(short.type(for: .text, on: .mysql, isKey: true) == "varchar(191)")
        #expect(try await profile([String(repeating: "x", count: 70_000)]).type(for: .text, on: .mysql, isKey: false) == "mediumtext")
    }

    @Test func theLineWithoutAValueDependsOnWhatEmptyFieldsAre() async throws {
        let text = "a,b\n1,x\n\"\",x\n,x\n\\N,x\n"
        let profile = try await withFile(text) { file in
            try CSVColumnProfile.all(
                of: file.rows(hasHeader: true, removesFormulaProtection: false), columnCount: 2, nullMarker: #"\N"#
            )
        }
        #expect(profile[0].firstNullLine(emptyFields: .null) == 3)
        #expect(profile[0].firstNullLine(emptyFields: .asWritten) == 4)
        #expect(profile[0].firstNullLine(emptyFields: .text) == 5)
        #expect(profile[1].firstNullLine(emptyFields: .null) == nil)
    }
}

@Suite("Names of a new table from a CSV file")
struct CSVNamesTests {
    @Test func everyColumnGetsANameThatNeedsNoQuotes() {
        let header = ["First Name", "Order", "", "Mã KH", "first-name", "2024", "xmin", "a%", "_id", "order_"]
        #expect(CSVNames.columns(header, on: .postgres)
            == ["first_name", "order_", "column_3", "mã_kh", "first_name_2", "_2024", "xmin_", "a", "_id", "order__2"])
        #expect(CSVNames.columns(["First Name", "GROUP"], on: .mysql) == ["First_Name", "GROUP_"])
    }

    @Test func aLongNameIsCutBetweenLetters() throws {
        let names = CSVNames.columns([String(repeating: "ấ", count: 40), String(repeating: "ấ", count: 40)], on: .postgres)
        #expect(names.allSatisfy { $0.utf8.count <= 63 })
        #expect(Set(names).count == 2)
        #expect(names[1].hasSuffix("_2"))
    }

    @Test func theTableIsNamedAfterTheFile() {
        #expect(CSVNames.table(ofFile: "Sales 2026.csv", on: .postgres) == "sales_2026")
        #expect(CSVNames.table(ofFile: "table.csv", on: .sqlite) == "table_")
        #expect(CSVNames.table(ofFile: "…csv", on: .sqlite) == "csv")
        #expect(CSVNames.table(ofFile: "", on: .sqlite) == "import")
    }

    @Test func aFirstRowWithValuesIsNoHeader() {
        for value in ["5", "2026-01-31", "true"] { #expect(CSVValueKind.isPlainlyAValue(value), "\(value)") }
        for name in ["id", "2024 total", "00123", ""] { #expect(!CSVValueKind.isPlainlyAValue(name), "\(name)") }
    }
}

/// A table made from a file on a server: that every value comes back, and
/// what is left when the import ends early. The connection is taken for a
/// production one, so that a statement which the one question does not cover
/// would be refused.
private enum NewTableCheck {
    static let header = "id,code,amount,rate,active,day,at,moment,note"
    static let rows = [
        "1,00123,12.50,0.25,true,2026-01-31,08:05:00,2026-01-31T08:05:00,\"Ấn, 👍\"",
        "2,,-3.25,1.5,FALSE,2024-02-29,23:59:59,2026-01-31 08:05:01,",
    ]

    static func run(_ config: ConnectionConfig, _ body: (Session, String) async throws -> Void) async throws {
        let manager = ConnectionManager()
        let opened = try await manager.open(config)
        let session = Session(
            id: opened.id, profileID: opened.profileID, isProduction: true, config: opened.config,
            connection: opened.connection, capabilities: opened.capabilities, dialect: opened.dialect,
            driverDisplayName: opened.driverDisplayName, tunnel: opened.tunnel, recordHistory: false
        )
        let name = "berry_new_\(UUID().uuidString.prefix(8).lowercased())"
        var failure: (any Error)?
        do { try await body(session, name) } catch { failure = error }
        try? await send("DROP TABLE \(name)", session)
        await manager.close(session.id)
        if let failure { throw failure }
    }

    static func send(_ sql: String, _ session: Session) async throws { for try await _ in session.connection.execute(sql) {} }

    static func texts(_ sql: String, _ session: Session) async throws -> [[String?]] {
        var rows: [[String?]] = []
        for try await event in session.connection.execute(sql) {
            if case .rows(let batch) = event { rows += batch.map { $0.map(\.displayString) } }
        }
        return rows
    }

    /// Imports as the tab does. sqld ends a transaction that has been open for
    /// 5 seconds while another connection waits to write, which on a busy
    /// machine happens to an import of three rows. Such an import has to leave
    /// everything as it was, and says no more, so it is made again.
    static func importing(
        _ text: String, into name: String, keyed: Bool = true, stoppingAfter limit: Int = .max, _ session: Session
    ) async throws -> CSVImporter.Result {
        func once() async throws -> CSVImporter.Result {
            try await importingOnce(text, into: name, keyed: keyed, stoppingAfter: limit, session)
        }
        guard session.config.driver == .libsql else { return try await once() }
        let wasThere = try await exists(name, session)
        for _ in 1..<5 {
            do {
                let result = try await once()
                guard result.failure?.message.contains(LibSQLHTTPClient.transactionTimeLimit) == true else { return result }
                #expect(result.insertedRows == 0 && !result.leavesTable)
            } catch let error as DriverError where error.isStopByServer {
                // It can come as the answer to the ROLLBACK, too, which the
                // connection then still waits for.
                try? await send("ROLLBACK", session)
            }
            #expect(try await exists(name, session) == wasThere)
        }
        return try await once()
    }

    /// Expects one question.
    private static func importingOnce(
        _ text: String, into name: String, keyed: Bool, stoppingAfter limit: Int, _ session: Session
    ) async throws -> CSVImporter.Result {
        try await withFile(text) { file in
            let driver = session.config.driver
            let rows = file.rows(hasHeader: true, removesFormulaProtection: false)
            let profiles = try CSVColumnProfile.all(of: rows, columnCount: file.columnCount, nullMarker: "")
            let names = CSVNames.columns(try #require(file.head.first).fields, on: driver)
            let characterSet = try await SchemaCatalog(session: session).characterSetOfNewTables(in: nil)
            var columns: [ColumnDesign] = [], mapping: [CSVImporter.ColumnMapping] = []
            for (index, profile) in profiles.enumerated() {
                let kind = profile.likelyKind(on: driver), isKey = keyed && index == 0
                let type = try #require(profile.type(for: kind, on: driver, isKey: isKey))
                let declared = try #require(profile.declaration(for: kind, on: driver, isKey: isKey, characterSet: characterSet))
                columns.append(ColumnDesign(name: names[index], type: declared, isNullable: !isKey, isPrimaryKey: isKey))
                mapping.append(.init(
                    csvIndex: index, tableColumn: names[index], catalogType: type, isTruthValue: kind == .trueOrFalse
                ))
            }
            let prompter = RecordingPrompter(.typeExpectedName)
            let (design, columnMapping) = (TableDesign(name: name, columns: columns), mapping)
            defer {
                #expect(prompter.prompts.map(\.level) == [.confirm(.importOnProduction(table: name))])
            }
            return try await Task {
                try await CSVImporter.import(
                    records: rows, into: TableRef(name: name), mapping: columnMapping, mode: .create(design), batchSize: 1,
                    on: session, presenter: prompter,
                    onProgress: { count in if count >= limit { withUnsafeCurrentTask { $0?.cancel() } } }
                )
            }.value
        }
    }

    static func exists(_ name: String, _ session: Session) async throws -> Bool {
        try await SchemaCatalog(session: session).objects().contains { $0.name == name }
    }

    /// Whether a table can have the name that `routine`, a statement with `%`
    /// for the name, gives to something else, and one that differs in case.
    static func names(_ config: ConnectionConfig, _ routine: String, kind: String, isFree: Bool, tellsCaseApart: Bool? = nil) async throws {
        func isAccepted(_ sql: String, _ session: Session) async -> Bool { (try? await send(sql, session)) != nil }
        try await run(config) { session, name in
            try await send(routine.replacingOccurrences(of: "%", with: name), session)
            #expect(await isAccepted("CREATE TABLE \(name) (a INT)", session) == isFree)
            try await send("DROP \(kind) \(name)", session)
            guard let tellsCaseApart else { return }
            let other = session.dialect.quoteIdentifier(name.uppercased())
            #expect(await isAccepted("CREATE TABLE \(other) (a INT)", session) == tellsCaseApart)
            if tellsCaseApart { try await send("DROP TABLE \(other)", session) }
        }
    }

    /// `leavesTable` on an engine that saves a CREATE TABLE at once.
    static func all(_ config: ConnectionConfig, leavesTable: Bool = false) async throws {
        try await run(config) { session, name in
            let file = ([header] + rows).joined(separator: "\n")
            #expect(try await importing(file, into: name, session) == .init(insertedRows: 2, failure: nil))
            let stored = try await texts("SELECT * FROM \(name) ORDER BY id", session)
            #expect(stored.map { $0[0] } == ["1", "2"])
            #expect(stored.map { $0[1] } == ["00123", nil])
            #expect(stored.map { $0[2].flatMap(Double.init) } == [12.5, -3.25])
            #expect(stored.map { $0[3].flatMap(Double.init) } == [0.25, 1.5])
            #expect(stored.map { ["1", "true", "t"].contains($0[4]?.lowercased() ?? "") } == [true, false])
            // As the server writes them: not every driver reads these types.
            let moments = try await texts(
                "SELECT CAST(day AS CHAR(40)), CAST(at AS CHAR(40)), CAST(moment AS CHAR(40)) FROM \(name) ORDER BY id", session
            )
            #expect(moments.map { $0[0]?.prefix(10) } == ["2026-01-31", "2024-02-29"])
            #expect(moments.map { $0[1]?.prefix(8) } == ["08:05:00", "23:59:59"])
            #expect(moments.map { $0[2]?.contains("08:05:00") } == [true, false])
            #expect(moments.map { $0[2]?.contains("08:05:01") } == [false, true])
            #expect(stored.map { $0[8] } == ["Ấn, 👍", nil])

            // The table is there now, and it is not replaced.
            await #expect(throws: DriverError.self) { try await importing(file, into: name, session) }
            #expect(try await texts("SELECT id FROM \(name)", session).count == 2)
        }
        try await run(config) { session, name in
            let twice = try await importing("id,v\n1,a\n2,b\n1,c\n", into: name, session)
            #expect(twice.failure?.line == 4)
            #expect(twice.insertedRows == 0)
            #expect(twice.leavesTable == leavesTable)
            #expect(try await exists(name, session) == leavesTable)
        }
        try await run(config) { session, name in
            do {
                _ = try await importing("id,v\n1,a\n2,b\n3,c\n", into: name, stoppingAfter: 2, session)
                Issue.record("The import was not stopped")
            } catch is CancellationError {
                #expect(!leavesTable)
            } catch let stays as CSVImporter.CreatedTableStays {
                #expect(leavesTable)
                #expect(stays.cause is CancellationError)
            }
            #expect(try await exists(name, session) == leavesTable)
        }
    }
}

@Suite("CSV file into a new table, SQLite")
struct SQLiteCSVNewTableTests {
    @Test func theTableHoldsTheFileOrIsNotMade() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        try await NewTableCheck.all(.sqlite(path: ":memory:"))
    }

    /// The server's words are thrown, and nothing is left.
    @Test func aRefusedCreationChangesNothing() async throws {
        let refused = DriverError.queryFailed(message: "permission denied for schema public", code: nil)
        let connection = RecordedConnection(matching: .contains, replies: [.fails("CREATE TABLE", with: refused)])
        let session = Session(
            id: UUID(), profileID: UUID(), isProduction: false, config: ConnectionConfig(driver: .sqlite, name: "Shop"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: TestSQLDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let design = TableDesign(name: "t", columns: [ColumnDesign(name: "a")])
        let error = await #expect(throws: DriverError.self) {
            try await CSVImporter.import(
                records: [CSVParser.Record(line: 2, fields: ["x"])], into: TableRef(name: "t"),
                mapping: [.init(csvIndex: 0, tableColumn: "a")], mode: .create(design), on: session, presenter: nil
            )
        }
        #expect(error?.localizedDescription == refused.localizedDescription)
        #expect(!connection.statements.contains { $0.hasPrefix("INSERT") })
        #expect(connection.statements.last == "ROLLBACK")
    }
}

/// MySQL saves a CREATE TABLE at once, so one that ended without an answer
/// may have made the table all the same.
@Suite("CSV file into a new table, a creation without an answer")
struct UnansweredCSVNewTableTests {
    private func onMySQL(
        _ replies: [RecordedConnection.Reply], hold: (@Sendable (String) async -> Void)? = nil,
        _ body: (Session) async throws -> Void
    ) async throws {
        let session = Session(
            id: UUID(), profileID: UUID(), isProduction: false, config: ConnectionConfig(driver: .mysql, name: "Shop"),
            connection: RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.mysql)] + replies, hold: hold),
            capabilities: Capabilities(transactions: true), dialect: MySQLDialect(), driverDisplayName: "Recorded",
            tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        try await body(session)
    }

    private static func importing(on session: Session) async throws -> CSVImporter.Result {
        let design = TableDesign(name: "t", columns: [ColumnDesign(name: "a", type: "text")])
        return try await CSVImporter.import(
            records: [CSVParser.Record(line: 2, fields: ["x"])], into: TableRef(name: "t"),
            mapping: [.init(csvIndex: 0, tableColumn: "a")], mode: .create(design), on: session, presenter: nil
        )
    }

    @Test func aTableThatTheServerFinishedAfterStopStays() async throws {
        let (created, creation) = AsyncStream<Void>.makeStream()
        let (stopped, stop) = AsyncStream<Void>.makeStream()
        try await onMySQL([], hold: { sql in
            guard sql.hasPrefix("CREATE TABLE") else { return }
            creation.yield()
            for await _ in stopped {}
        }) { session in
            let importing = Task {
                defer { creation.finish() }
                return try await Self.importing(on: session)
            }
            for await _ in created { break }
            importing.cancel()
            stop.finish()
            let error = await #expect(throws: CSVImporter.CreatedTableStays.self) { try await importing.value }
            #expect(error?.cause.isCancellation == true)
            #expect(error?.isCertain == true)
        }
    }

    /// The table has no rows yet, so one with rows is somebody else's, and it
    /// must not be offered for removal.
    @Test func aTableWithRowsIsNotTheNewOne() async throws {
        let missing = DriverError.queryFailed(message: "Table 'shop.t' doesn't exist", code: 1146)
        for reply in [
            RecordedConnection.Reply.rows("SELECT *", columns: ["a"], rows: [[.text("x")]]), .fails("SELECT *", with: missing),
        ] {
            try await onMySQL([.fails("CREATE TABLE", with: DriverError.cancelled), reply]) { session in
                let error = await #expect(throws: DriverError.self) { try await Self.importing(on: session) }
                #expect(error?.isCancellation == true)
            }
        }
    }

    @Test func aLostConnectionLeavesOpenWhetherTheTableIsThere() async throws {
        let lost = RecordedConnection.Reply.fails("CREATE TABLE", with: DriverError.connectionLost("gone"))
        try await onMySQL([lost, .fails("SELECT *", with: DriverError.notConnected)]) { session in
            let error = await #expect(throws: CSVImporter.CreatedTableStays.self) { try await Self.importing(on: session) }
            #expect(error?.cause.isLostConnection == true)
            #expect(error?.isCertain == false)
        }
    }
}

@Suite("CSV file into a new table, PostgreSQL", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresCSVNewTableTests {
    @Test(arguments: TestServer.postgresFamily)
    func theTableHoldsTheFileOrIsNotMade(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        try await NewTableCheck.all(GridFilterCheck.config(.postgres, server))
    }

    @Test(arguments: TestServer.postgresFamily)
    func aFunctionLeavesItsNameFree(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        try await NewTableCheck.names(
            GridFilterCheck.config(.postgres, server), "CREATE FUNCTION %() RETURNS INT LANGUAGE sql AS 'SELECT 1'",
            kind: "FUNCTION", isFree: true, tellsCaseApart: true
        )
    }
}

@Suite("CSV file into a new table, MySQL and MariaDB", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLCSVNewTableTests {
    @Test(arguments: TestServer.mysqlFamily)
    func theTableHoldsTheFileOrIsSaidToStay(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        try await NewTableCheck.all(GridFilterCheck.config(.mysql, server), leavesTable: true)
    }

    /// The database has no place for the letters of the file.
    @Test(arguments: TestServer.mysqlFamily)
    func aTextKeepsItsLettersInANarrowDatabase(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let database = "berry_narrow_\(UUID().uuidString.prefix(8).lowercased())"
        let narrow = ConnectionConfig(
            driver: .mysql, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: database
        )
        try await NewTableCheck.run(GridFilterCheck.config(.mysql, server)) { admin, _ in
            try await NewTableCheck.send("CREATE DATABASE \(database) CHARACTER SET latin1", admin)
            var failure: (any Error)?
            do {
                try await NewTableCheck.run(narrow) { session, name in
                    #expect(try await SchemaCatalog(session: session).characterSetOfNewTables(in: nil) == "latin1")
                    let result = try await NewTableCheck.importing("id,note\n1,Ấn 👍\n2,plain\n", into: name, session)
                    #expect(result == .init(insertedRows: 2, failure: nil))
                    let stored = try await NewTableCheck.texts("SELECT note FROM \(name) ORDER BY id", session)
                    #expect(stored == [["Ấn 👍"], ["plain"]])
                }
            } catch {
                failure = error
            }
            try? await NewTableCheck.send("DROP DATABASE \(database)", admin)
            if let failure { throw failure }
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aFunctionLeavesItsNameFree(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        try await NewTableCheck.names(
            GridFilterCheck.config(.mysql, server), "CREATE FUNCTION %() RETURNS INT DETERMINISTIC NO SQL RETURN 1",
            kind: "FUNCTION", isFree: true
        )
    }
}

@Suite("CSV file into a new table, SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerCSVNewTableTests {
    @Test(arguments: TestServer.sqlServerFamily)
    func theTableHoldsTheFileOrIsNotMade(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        try await NewTableCheck.all(GridFilterCheck.config(.sqlserver, server))
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func aProcedureTakesItsName(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        try await NewTableCheck.names(
            GridFilterCheck.config(.sqlserver, server), "CREATE PROCEDURE % AS SELECT 1", kind: "PROCEDURE", isFree: false
        )
    }
}

@Suite("CSV file into a new table, libSQL", .enabled(if: LibSQLTestServer.libsql != nil), .oneAtATimeOnLibSQL)
struct LibSQLCSVNewTableTests {
    @Test func theTableHoldsTheFileOrIsNotMade() async throws {
        DriverRegistry.register(LibSQLDriver.self)
        let server = try #require(LibSQLTestServer.libsql)
        try await NewTableCheck.all(.libsql(
            host: "http://\(server.host):\(server.port)", port: server.port, authToken: server.authToken, tlsMode: .disable
        ))
    }
}
