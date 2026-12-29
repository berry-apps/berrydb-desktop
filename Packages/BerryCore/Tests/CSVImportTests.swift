import BerryDriverKit
import BerryDriverMySQL
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

@Suite("CSV parser & importer")
struct CSVImportTests {
    // MARK: - Parser

    @Test func parsesSimpleRows() {
        let records = CSVParser.parse("a,b,c\n1,2,3\n4,5,6")
        #expect(records.map(\.fields) == [["a", "b", "c"], ["1", "2", "3"], ["4", "5", "6"]])
        #expect(records.map(\.line) == [1, 2, 3])
    }

    @Test func handlesQuotedFieldsWithCommasAndQuotes() {
        let records = CSVParser.parse(#"name,note"# + "\n" + #""Smith, John","he said ""hi""""#)
        #expect(records[1].fields == ["Smith, John", #"he said "hi""#])
    }

    @Test func handlesQuotedNewlinesAndTracksStartLine() {
        let text = "id,body\n1,\"line one\nline two\"\n2,ok"
        let records = CSVParser.parse(text)
        #expect(records.count == 3)
        #expect(records[1].fields == ["1", "line one\nline two"])
        // Record 2 ("2,ok") starts on physical line 4 because the quoted field
        // spanned an extra line.
        #expect(records[2].line == 4)
        #expect(records[2].fields == ["2", "ok"])
    }

    @Test func distinguishesEmptyFieldFromMissing() {
        let records = CSVParser.parse("a,b,c\n1,,3")
        #expect(records[1].fields == ["1", "", "3"])
    }

    @Test func skipsBlankLines() {
        let records = CSVParser.parse("a\n\n\nb\n")
        #expect(records.map(\.fields) == [["a"], ["b"]])
    }

    @Test func supportsAlternateDelimiter() {
        let records = CSVParser.parse("a;b;c", delimiter: ";")
        #expect(records[0].fields == ["a", "b", "c"])
    }

    // MARK: - Importer (integration against SQLite)

    private func makeSession() async throws -> (Session, String) {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-import-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        let session = try await ConnectionManager().open(.sqlite(path: path))
        return (session, path)
    }

    private func exec(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    @Test func importsMappedRowsInBatches() async throws {
        let (session, path) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: path) }
        _ = try await exec("CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT, city TEXT)", on: session)

        // CSV columns: name, id, city → mapped by index to table columns.
        let records = CSVParser.parse("name,id,city\nAn,1,Hanoi\nBinh,2,\nChi,3,Hue")
        let dataRows = Array(records.dropFirst())   // strip header
        let result = try await CSVImporter.import(
            records: dataRows,
            into: TableRef(name: "people"),
            mapping: [
                .init(csvIndex: 1, tableColumn: "id"),
                .init(csvIndex: 0, tableColumn: "name"),
                .init(csvIndex: 2, tableColumn: "city"),
            ],
            batchSize: 2,
            on: session
        )
        #expect(result.failure == nil)
        #expect(result.insertedRows == 3)

        let rows = try await exec("SELECT id, name, city FROM people ORDER BY id", on: session)
        #expect(rows == [
            [.int(1), .text("An"), .text("Hanoi")],
            [.int(2), .text("Binh"), .null],   // empty field → NULL
            [.int(3), .text("Chi"), .text("Hue")],
        ])
    }

    @Test func reportsFailingSourceLineAndRollsBack() async throws {
        let (session, path) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: path) }
        _ = try await exec("CREATE TABLE t (id INTEGER PRIMARY KEY)", on: session)
        _ = try await exec("INSERT INTO t VALUES (2)", on: session)

        // Row for id=2 collides with the existing PK; it is on source line 3.
        let records = CSVParser.parse("id\n1\n2\n3")
        let dataRows = Array(records.dropFirst())
        let result = try await CSVImporter.import(
            records: dataRows,
            into: TableRef(name: "t"),
            mapping: [.init(csvIndex: 0, tableColumn: "id")],
            batchSize: 10,
            on: session
        )
        #expect(result.insertedRows == 0)
        #expect(result.failure?.line == 3)

        // All-or-nothing: only the pre-existing row remains.
        let rows = try await exec("SELECT id FROM t ORDER BY id", on: session)
        #expect(rows == [[.int(2)]])
    }

    // MARK: - Binary columns

    private static let binaryMapping: [CSVImporter.ColumnMapping] = [
        .init(csvIndex: 0, tableColumn: "id", catalogType: "INTEGER"),
        .init(csvIndex: 1, tableColumn: "photo", catalogType: "BLOB"),
        .init(csvIndex: 2, tableColumn: "note", catalogType: "TEXT"),
    ]

    /// An exported file imports as the same values. A text column keeps text
    /// that looks like a binary value.
    @Test func exportedBinaryValuesImportAsTheSameBytes() async throws {
        let (session, path) = try await makeSession()
        defer { try? FileManager.default.removeItem(atPath: path) }
        for table in ["source", "copy"] {
            _ = try await exec("CREATE TABLE \(table) (id INTEGER PRIMARY KEY, photo BLOB, note TEXT)", on: session)
        }
        let long = BerryValue.bytes(Data((0..<1000).map { UInt8(truncatingIfNeeded: $0) }))
        let stored: [[BerryValue]] = [
            [.int(1), long, .text("0x41")], [.int(2), .bytes(Data()), .null], [.int(3), .null, .text(#"\x41"#)],
        ]
        for row in stored {
            let literals = row.map(session.dialect.literal).joined(separator: ", ")
            _ = try await exec("INSERT INTO source VALUES (\(literals))", on: session)
        }
        let file = URL(fileURLWithPath: path + ".csv")
        defer { try? FileManager.default.removeItem(at: file) }
        try await ExportEngine.export(
            stream: QueryService.execute("SELECT * FROM source ORDER BY id", on: session, autoLimit: nil),
            to: file, format: .csv()
        )
        let records = CSVParser.parse(try String(contentsOf: file, encoding: .utf8))
        let result = try await CSVImporter.import(
            records: Array(records.dropFirst()), into: TableRef(name: "copy"), mapping: Self.binaryMapping, on: session
        )
        #expect(result == CSVImporter.Result(insertedRows: 3, failure: nil))
        #expect(try await exec("SELECT * FROM copy ORDER BY id", on: session) == stored)
    }

    /// A long value of a file that holds only its start is refused by line,
    /// before anything is asked or sent.
    @Test func aShortenedBinaryValueImportsNothing() async throws {
        let connection = RecordedConnection()
        let session = session(on: connection, transactions: .sqlite)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let shortened = try #require(BerryValue.bytes(Data(count: 100)).displayString)
        await #expect(throws: CSVImporter.IncompleteBinaryValue(line: 3, column: "photo")) {
            try await CSVImporter.import(
                records: [.init(line: 2, fields: ["1", "0x01"]), .init(line: 3, fields: ["2", shortened])],
                into: TableRef(name: "copy"), mapping: Self.binaryMapping, on: session
            )
        }
        #expect(connection.statements.isEmpty)
    }

    /// Rows with files in them are sent in smaller batches than asked for: a
    /// server refuses a statement above its limit, and no line would be to
    /// blame. A row that is larger on its own is sent alone.
    @Test func rowsWithLargeValuesAreSentInSmallerBatches() async throws {
        let half = "0x" + String(repeating: "ab", count: 40), whole = "0x" + String(repeating: "cd", count: 200)
        let connection = RecordedConnection(matching: .contains, replies: [])
        let fields = [half, half, half, whole, "0x01", "0x02"]
        let result = try await CSVImporter.import(
            records: fields.enumerated().map { CSVParser.Record(line: $0.offset + 2, fields: ["\($0.offset)", $0.element]) },
            into: TableRef(name: "copy"), mapping: Self.binaryMapping, batchSize: 100, batchByteLimit: 200,
            on: session(on: connection, transactions: .none)
        )
        #expect(result == CSVImporter.Result(insertedRows: 6, failure: nil))
        #expect(connection.statements.map { $0.components(separatedBy: "\n  (").count - 1 } == [2, 1, 1, 2])
    }

    // MARK: - Importer on an engine without transactions

    private func session(
        on connection: RecordedConnection, transactions: TransactionDialect, driver: DriverID = .dynamodb
    ) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: driver, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true),
            dialect: TestSQLDialect(transactions: transactions),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
    }

    /// Five rows in batches of two, of which the batch holding 4 fails.
    private func importFiveRows(on session: Session) async throws -> CSVImporter.Result {
        try await CSVImporter.import(
            records: (1...5).map { CSVParser.Record(line: $0 + 1, fields: ["\($0)"]) },
            into: TableRef(name: "t"), mapping: [.init(csvIndex: 0, tableColumn: "id")], batchSize: 2, on: session
        )
    }

    /// Replaying a batch row by row writes the rows before the bad one, and
    /// nothing rolls them back here.
    @Test func nonTransactionalImportDoesNotReplayFailedBatch() async throws {
        let refused = DriverError.queryFailed(message: "refused", code: nil)
        let connection = RecordedConnection(matching: .contains, replies: [.fails("('4')", with: refused)])

        _ = try await importFiveRows(on: session(on: connection, transactions: .none))

        #expect(connection.statements == [
            "INSERT INTO \"t\" (\"id\") VALUES\n  ('1'),\n  ('2')",
            "INSERT INTO \"t\" (\"id\") VALUES\n  ('3'),\n  ('4')",
        ])
    }

    @Test func reportsRowsAlreadyApplied() async throws {
        let refused = DriverError.queryFailed(message: "refused", code: nil)
        let connection = RecordedConnection(matching: .contains, replies: [.fails("('4')", with: refused)])

        let result = try await importFiveRows(on: session(on: connection, transactions: .none))

        #expect(result.insertedRows == 2)
        #expect(result.failure == CSVImporter.Failure(line: 4, lastLine: 5, message: refused.localizedDescription))
    }

    /// With a transaction the same failure leaves no rows, and the replay
    /// names the one line.
    @Test func transactionalImportReportsNoRowsAndTheExactLine() async throws {
        let refused = DriverError.queryFailed(message: "refused", code: nil)
        let connection = RecordedConnection(matching: .contains, replies: [.fails("('4')", with: refused)])
        let session = session(on: connection, transactions: .sqlite)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let result = try await importFiveRows(on: session)

        #expect(result.insertedRows == 0)
        #expect(result.failure == CSVImporter.Failure(line: 5, message: refused.localizedDescription))
    }

    /// A refused COMMIT is no line's fault, so there is no batch to replay.
    @Test func aRefusedCommitIsThrown() async throws {
        let refused = DriverError.queryFailed(message: "deferred constraint", code: nil)
        let connection = RecordedConnection(matching: .contains, replies: [.fails("COMMIT", with: refused)])
        let session = session(on: connection, transactions: .sqlite)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        await #expect(throws: DriverError.self) { try await self.importFiveRows(on: session) }
        #expect(connection.statements.last == "ROLLBACK")
        #expect(connection.statements.filter { $0 == "BEGIN IMMEDIATE" }.count == 1)
    }

    // MARK: - Stop and a lost connection

    /// Sent, the batch can have been stored although no answer came, so it is
    /// named with the rows that are known to stay.
    @Test func anUnansweredBatchIsNamed() async throws {
        let lost = DriverError.connectionLost("closed")
        let replies = [RecordedConnection.Reply.fails("('4')", with: lost)]
        let kept = try await importFiveRows(on: session(on: RecordedConnection(matching: .contains, replies: replies), transactions: .none))
        #expect(kept.insertedRows == 2)
        #expect(kept.failure == .init(line: 4, lastLine: 5, message: lost.localizedDescription, cause: .unanswered))

        // The server undoes a transaction whose connection is gone.
        let connection = RecordedConnection(matching: .contains, replies: replies)
        let session = session(on: connection, transactions: .sqlite)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let undone = try await importFiveRows(on: session)
        #expect(undone.insertedRows == 0)
        #expect(undone.failure == .init(line: 4, lastLine: 5, message: lost.localizedDescription))
        #expect(connection.statements.filter { $0.contains("('4')") }.count == 1)
    }

    @Test func aCommitWithoutAnAnswerLeavesTheRowsUnknown() async throws {
        let lost = DriverError.connectionLost("closed")
        let session = session(
            on: RecordedConnection(matching: .contains, replies: [.fails("COMMIT", with: lost)]), transactions: .sqlite
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let result = try await importFiveRows(on: session)
        #expect(result.insertedRows == 0)
        #expect(result.failure?.cause == .unanswered)
        #expect(result.failure?.line == nil)
    }

    /// Stopped after its first batch.
    private func stopped(on session: Session) async throws -> CSVImporter.Result {
        let (progress, continuation) = AsyncStream.makeStream(of: Int.self)
        let task = Task {
            try await CSVImporter.import(
                records: (1...5).map { CSVParser.Record(line: $0 + 1, fields: ["\($0)"]) },
                into: TableRef(name: "t"), mapping: [.init(csvIndex: 0, tableColumn: "id")], batchSize: 2, on: session,
                onProgress: { count in
                    withUnsafeCurrentTask { $0?.cancel() }
                    continuation.yield(count)
                }
            )
        }
        let result = await task.result
        continuation.finish()
        var sent: [Int] = []
        for await count in progress { sent.append(count) }
        #expect(sent == [2])
        return try result.get()
    }

    @Test func aStoppedImportSaysHowManyRowsStay() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [])
        let result = try await stopped(on: session(on: connection, transactions: .none))
        #expect(result.insertedRows == 2)
        #expect(result.failure?.cause == .stopped)
        #expect(result.failure?.line == nil)
        #expect(connection.statements.count == 1)
    }

    /// Stopped while the server works on the second batch, which it may store
    /// all the same.
    @Test func aBatchInFlightWhenStoppedIsNamed() async throws {
        let held = HeldStatement("('3')")
        let connection = RecordedConnection(matching: .contains, replies: [], hold: held.hold)
        let session = session(on: connection, transactions: .none)
        let task = Task { try await importFiveRows(on: session) }
        try await until { connection.statements.count == 2 }
        task.cancel()
        let result = try await task.value
        #expect(result.insertedRows == 2)
        #expect(result.failure?.cause == .stopped)
        #expect(result.failure?.line == 4)
        #expect(result.failure?.lastLine == 5)
    }

    @Test func aStoppedImportLeavesNothingBehindATransaction() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [])
        let session = session(on: connection, transactions: .sqlite)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        await #expect(throws: CancellationError.self) { try await self.stopped(on: session) }
        #expect(connection.statements.last == "ROLLBACK")
    }

    private struct CutOff: CSVRowSource {
        let count = 5
        func makeReader() -> () throws -> CSVParser.Record? { [CSVParser.Record(line: 2, fields: ["1"])].makeReader() }
    }

    /// What was checked and counted before is not what would be written.
    @Test func aFileThatEndsEarlyIsNotImported() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [])
        let session = session(on: connection, transactions: .sqlite)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        await #expect(throws: CSVFile.Changed.self) {
            try await CSVImporter.import(
                records: CutOff(), into: TableRef(name: "t"), mapping: [.init(csvIndex: 0, tableColumn: "id")], on: session
            )
        }
        #expect(connection.statements.last == "ROLLBACK")
    }

    // MARK: - A MySQL table that keeps its rows

    /// A session with transactions, and a table whose engine has them or not.
    private func mysql(_ connection: RecordedConnection) -> Session {
        session(on: connection, transactions: .sqlite, driver: .mysql)
    }

    private func connection(
        engine: String = "MyISAM", undoes: Bool? = false, replies: [RecordedConnection.Reply] = [],
        hold: (@Sendable (String) async -> Void)? = nil
    ) -> RecordedConnection {
        RecordedConnection(matching: .contains, replies: replies, hold: hold, tableStats: TableStats(
            estimatedRowCount: nil, sizeBytes: nil, engine: engine, engineSupportsTransactions: undoes, comment: nil
        ))
    }

    /// The ROLLBACK succeeds and undoes nothing. A replay would store the
    /// rows of the failed batch once more.
    @Test func aTableWithoutTransactionsKeepsTheRowsBeforeTheFailure() async throws {
        let refused = DriverError.queryFailed(message: "refused", code: nil)
        let connection = connection(replies: [.fails("('4')", with: refused)])
        let session = mysql(connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let result = try await importFiveRows(on: session)

        #expect(result.insertedRows == 2)
        #expect(result.failure == .init(
            line: 4, lastLine: 5, message: refused.localizedDescription, cause: .failedPartway(maximum: 1)
        ))
        #expect(connection.statements.filter { $0.contains("INSERT") }.count == 2)
    }

    /// A statement with one row stores it or not.
    @Test func aRefusedRowOfItsOwnIsNotInTheTable() async throws {
        let refused = DriverError.queryFailed(message: "refused", code: nil)
        let session = mysql(connection(replies: [.fails("('5')", with: refused)]))
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let result = try await importFiveRows(on: session)

        #expect(result.insertedRows == 4)
        #expect(result.failure == .init(line: 6, message: refused.localizedDescription))
    }

    @Test func aStoppedImportSaysHowManyRowsATableWithoutTransactionsKeeps() async throws {
        let session = mysql(connection())
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let result = try await stopped(on: session)

        #expect(result.insertedRows == 2)
        #expect(result.failure?.cause == .stopped)
        #expect(result.failure?.line == nil)
    }

    /// The connection is lost at the COMMIT, which has nothing left to save.
    @Test func aTableWithoutTransactionsHoldsEveryRowBeforeTheCommit() async throws {
        let session = mysql(connection(replies: [.fails("COMMIT", with: DriverError.connectionLost("closed"))]))
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        #expect(try await importFiveRows(on: session) == .init(insertedRows: 5, failure: nil))
    }

    /// The rows of the statement in progress can be stored too.
    @Test func aBatchStoppedOnATableWithoutTransactionsIsNamed() async throws {
        let held = HeldStatement("('3')")
        let connection = connection(hold: held.hold)
        let session = mysql(connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let task = Task { try await importFiveRows(on: session) }
        try await until { connection.statements.contains { $0.contains("('3')") } }
        task.cancel()

        let result = try await task.value

        #expect(result.insertedRows == 2)
        #expect(result.failure?.cause == .stopped)
        #expect(result.failure?.line == 4 && result.failure?.lastLine == 5)
    }

    @Test func aConnectionLostOnATableWithoutTransactionsLeavesTheBatchInDoubt() async throws {
        let session = mysql(connection(replies: [.fails("('4')", with: DriverError.connectionLost("closed"))]))
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let result = try await importFiveRows(on: session)

        #expect(result.insertedRows == 2)
        #expect(result.failure?.cause == .unanswered)
        #expect(result.failure?.line == 4 && result.failure?.lastLine == 5)
    }

    /// Outside the transaction the read would wait inside the driver behind a
    /// statement that runs, where neither the notice about the wait nor Stop
    /// reaches it.
    @Test func theEngineIsReadOnceItIsTheImportsTurn() async throws {
        let connection = connection()
        let session = mysql(connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let turn = try #require(try await session.enter(.edits, alone: true))
        let task = Task { try await importFiveRows(on: session) }
        try await session.gate.untilQueued(1)
        #expect(connection.calls.isEmpty)
        turn.leave()
        _ = try await task.value

        let read = try #require(connection.calls.firstIndex { $0.entryPoint == .tableStats })
        let insert = try #require(connection.calls.firstIndex { $0.sql?.contains("INSERT") == true })
        #expect(read > 0 && read < insert)
    }

    /// Nothing promises then that the rows were undone, nor how many stayed.
    @Test func anEngineThatCannotBeReadLeavesEveryRowInDoubt() async throws {
        let refused = DriverError.queryFailed(message: "refused", code: nil)
        let connection = RecordedConnection(matching: .contains, replies: [.fails("('4')", with: refused)])
        let session = mysql(connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let result = try await importFiveRows(on: session)

        #expect(result == .init(insertedRows: 0, failure: .init(
            line: 2, lastLine: 5, message: refused.localizedDescription, cause: .unanswered
        )))
        #expect(connection.statements.filter { $0.contains("INSERT") }.count == 2)
    }

    @Test func aFileThatEndsEarlySaysSoBesideTheRowsThatStay() async throws {
        let session = mysql(connection())
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let result = try await CSVImporter.import(
            records: CutOff(), into: TableRef(name: "t"), mapping: [.init(csvIndex: 0, tableColumn: "id")], on: session
        )

        #expect(result.insertedRows == 1)
        #expect(result.failure?.kind == .fileChanged)
    }

    /// InnoDB, and a view, whose engine the server does not name.
    @Test(arguments: [true, nil])
    func aTableWithTransactionsKeepsNothing(undoes: Bool?) async throws {
        let refused = DriverError.queryFailed(message: "refused", code: nil)
        let session = mysql(connection(engine: "InnoDB", undoes: undoes, replies: [.fails("('4')", with: refused)]))
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let result = try await importFiveRows(on: session)

        #expect(result == .init(insertedRows: 0, failure: .init(line: 5, message: refused.localizedDescription)))
    }

    // MARK: - Empty fields

    @Test func anEmptyFieldIsStoredAsChosen() {
        let bare = CSVParser.Record(line: 2, fields: [""]), quoted = CSVParser.Record(line: 3, fields: [""], quotedEmptyFields: [0])
        func stored(_ value: CSVImporter.EmptyFieldValue) -> [String?] {
            let column = CSVImporter.ColumnMapping(csvIndex: 0, tableColumn: "a", emptyFields: value)
            return [bare, quoted, .init(line: 4, fields: []), .init(line: 5, fields: ["\\N"])].map {
                column.text(in: $0, nullMarker: "\\N")
            }
        }
        #expect(stored(.null) == [nil, nil, nil, nil])
        #expect(stored(.text) == ["", "", "", nil])
        #expect(stored(.asWritten) == [nil, "", nil, nil])
        #expect(CSVImporter.ColumnMapping(csvIndex: 0, tableColumn: "a").text(in: .init(line: 1, fields: ["\\N"]), nullMarker: nil) == "\\N")
    }

    @Test func theDefaultForAnEmptyFieldFitsTheColumn() {
        func fitting(_ type: String, nullable: Bool = true, _ fields: CSVFile.EmptyFields) -> CSVImporter.EmptyFieldValue {
            .fitting(ColumnInfo(name: "a", declaredType: type, isNullable: nullable, defaultValue: nil, isPrimaryKey: false), for: fields)
        }
        #expect(fitting("integer", .quoted) == .null)
        #expect(fitting("timestamp", nullable: false, .bare) == .null)
        #expect(fitting("varchar(20)", .bare) == .null)
        #expect(fitting("character varying(20)", [.bare, .quoted]) == .asWritten)
        #expect(fitting("nvarchar(max)", nullable: false, .bare) == .text)
        #expect(fitting("text", .quoted) == .text)
        // A type this app does not know can be one of characters, and the
        // value it had before an export must not become NULL.
        #expect(fitting("email_address", .quoted) == .text)
        #expect(fitting("set('x','y')", [.bare, .quoted]) == .asWritten)
    }

    /// A field ending in `\` must not swallow the closing quote of its
    /// literal under MySQL's default `sql_mode`, where the next field would
    /// then be read as SQL.
    @Test func mysqlBatchWithTrailingBackslash() {
        let sql = CSVImporter.insertSQL(
            [CSVParser.Record(line: 2, fields: [#"x\"#, ", (SELECT CURRENT_USER())) -- "])],
            into: TableRef(name: "t"),
            mapping: [.init(csvIndex: 0, tableColumn: "a"), .init(csvIndex: 1, tableColumn: "b")],
            dialect: MySQLDriver.dialect
        )
        #expect(sql == "INSERT INTO `t` (`a`, `b`) VALUES\n  (_utf8mb4 X'785c', ', (SELECT CURRENT_USER())) -- ')")
    }
}
