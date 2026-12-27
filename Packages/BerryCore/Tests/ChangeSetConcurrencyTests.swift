import BerryDriverDynamoDB
import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

extension ChangeSetTests {
    /// Sent one by one, the second UPDATE would look for the row under the key
    /// the first one had just replaced and change nothing.
    @Test func updatesOfSameRowCoalesceIntoOneStatement() {
        var changeSet = ChangeSet(table: TableRef(name: "users"), pkColumns: ["id"])
        changeSet.stageUpdate(pk: ["id": .int(1)], column: "id", value: .int(9))
        changeSet.stageUpdate(pk: ["id": .int(2)], column: "name", value: .text("other"))
        changeSet.stageUpdate(pk: ["id": .int(1)], column: "name", value: .text("first"))
        changeSet.stageUpdate(pk: ["id": .int(1)], column: "name", value: .text("last"))
        #expect(changeSet.statements(dialect: TestSQLDialect()) == [
            #"UPDATE "users" SET "name" = 'other' WHERE "id" = 2"#,
            #"UPDATE "users" SET "id" = 9, "name" = 'last' WHERE "id" = 1"#,
        ])
    }

    /// PartiQL takes one `SET` per attribute, and a write there is not
    /// compared with what was read, since nothing could undo the rest.
    @Test func updatesOfOneDynamoDBItemAreOneStatement() {
        var changeSet = ChangeSet(table: TableRef(name: "users"), pkColumns: ["id"])
        changeSet.stageUpdate(pk: ["id": .text("a")], column: "name", value: .text("x"), original: .text("old"))
        changeSet.stageUpdate(pk: ["id": .text("a")], column: "age", value: .int(3), original: .int(2))
        #expect(changeSet.statements(dialect: DynamoDBDriver.dialect) == [
            #"UPDATE "users" SET "name" = 'x' SET "age" = 3 WHERE "id" = 'a'"#
        ])
        #expect(changeSet.uncomparedColumns(dialect: DynamoDBDriver.dialect).isEmpty)
    }

    // MARK: The WHERE clause

    @Test(arguments: [
        ("integer", BerryValue.int(5), PostgresDriver.dialect, #""c" = 5"#),
        ("numeric(10,2)", .decimal("1.50"), PostgresDriver.dialect, #""c" = 1.50"#),
        ("character varying(20)", .text("it's"), PostgresDriver.dialect, #""c" = 'it''s'"#),
        ("jsonb", .json("{}"), PostgresDriver.dialect, #""c" = '{}'"#),
        ("json", .null, PostgresDriver.dialect, #""c" IS NULL"#),
        ("timestamp(3) with time zone", .timestamp(Date(timeIntervalSince1970: 1_700_000_000.123456), hasTimezone: true),
         PostgresDriver.dialect, #""c" = '2023-11-14 22:13:20.123456+00:00'"#),
        ("int(11) unsigned", .int(5), MySQLDriver.dialect, "`c` = 5"),
        ("varchar(50)", .text("one"), MySQLDriver.dialect, "`c` = _utf8mb4 'one' COLLATE utf8mb4_bin"),
        ("text", .text(#"a\b"#), MySQLDriver.dialect, "`c` = _utf8mb4 X'615c62' COLLATE utf8mb4_bin"),
        ("enum('a)','b')", .text("b"), MySQLDriver.dialect, "`c` = _utf8mb4 'b' COLLATE utf8mb4_bin"),
        ("date", .date(DateComponents(year: 2024, month: 2, day: 29)), MySQLDriver.dialect, "`c` = '2024-02-29'"),
        ("bit", .bool(true), SQLServerDriver.dialect, "[c] = 1"),
        ("money", .decimal("1.2345"), SQLServerDriver.dialect, "[c] = 1.2345"),
        ("varchar", .text("one"), SQLServerDriver.dialect, "[c] = N'one' COLLATE Latin1_General_100_BIN2"),
        ("nvarchar", .text("Ấn"), SQLServerDriver.dialect, "[c] = N'Ấn' COLLATE Latin1_General_100_BIN2"),
        ("datetime2", .text("2024-02-29T10:00:00.0000001"), SQLServerDriver.dialect, "[c] = '2024-02-29T10:00:00.0000001'"),
        ("datetimeoffset", .text("2024-02-29T10:00:00-03:30"), SQLServerDriver.dialect,
         "[c] = '2024-02-29T10:00:00-03:30' AND DATENAME(tz, [c]) = '-03:30'"),
        ("", .int(5), SQLiteDriver.dialect, #""c" = 5"#),
        ("", .text("one"), SQLiteDriver.dialect, #""c" = 'one'"#),
    ] as [(String, BerryValue, any SQLDialect, String)])
    func whereIncludesOriginalValueForComparableTypes(
        type: String, original: BerryValue, dialect: any SQLDialect, condition: String
    ) {
        var changeSet = ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"], catalogTypes: ["c": type])
        changeSet.stageUpdate(pk: ["id": .int(1)], column: "c", value: .int(9), original: original)
        let id = dialect.quoteIdentifier("id")
        #expect(changeSet.statements(dialect: dialect)[0].hasSuffix(" WHERE \(id) = 1 AND \(condition)"))
        #expect(changeSet.uncomparedColumns(dialect: dialect).isEmpty)
    }

    /// Types a driver rounds, shortens or hands on undecoded, types without
    /// an equality, and values too far from today for a `Date` to hold their
    /// microseconds.
    @Test(arguments: [
        ("real", BerryValue.double(0.1), PostgresDriver.dialect), ("double precision", .double(0.1), PostgresDriver.dialect),
        ("json", .json("{}"), PostgresDriver.dialect), ("bytea", .bytes(Data([1])), PostgresDriver.dialect),
        ("integer[]", .unknown(raw: Data([1]), typeName: "INT4[]"), PostgresDriver.dialect),
        ("mood", .text("happy"), PostgresDriver.dialect), ("", .text("x"), PostgresDriver.dialect),
        ("timestamp without time zone", .timestamp(Date(timeIntervalSince1970: 253_402_300_799), hasTimezone: false),
         PostgresDriver.dialect),
        ("timestamp without time zone", .timestamp(Date(timeIntervalSince1970: 3e9 + 0.5), hasTimezone: false),
         PostgresDriver.dialect),
        ("float", .double(0.1), MySQLDriver.dialect), ("json", .json("{}"), MySQLDriver.dialect),
        ("bit(4)", .int(3), MySQLDriver.dialect), ("blob", .bytes(Data([1])), MySQLDriver.dialect),
        ("date", .date(DateComponents(year: 0, month: 0, day: 0)), MySQLDriver.dialect),
        ("text", .text("one"), SQLServerDriver.dialect),
        ("datetime2", .unknown(raw: Data([1]), typeName: "x"), SQLServerDriver.dialect),
        ("code_type", .text("one"), SQLServerDriver.dialect),
        // No text the driver writes for the type, so its end is not an offset.
        ("datetimeoffset", .text("2024-02-29T10:00:00+7:00"), SQLServerDriver.dialect),
        ("datetimeoffset", .text("2024-02-29T10:00:00' OR '"), SQLServerDriver.dialect),
        ("datetimeoffset", .text("2024-02-29T10:00:00+07'00"), SQLServerDriver.dialect),
        ("datetimeoffset", .text("2024-02-29T10:00:00-1':00"), SQLServerDriver.dialect),
        ("datetimeoffset", .text("Ấn"), SQLServerDriver.dialect),
        ("REAL", .double(0.1), SQLiteDriver.dialect), ("BLOB", .bytes(Data([1])), SQLiteDriver.dialect),
        ("TEXT", .text("a\u{FFFD}"), SQLiteDriver.dialect), ("TEXT", .text("a\0b"), SQLiteDriver.dialect),
    ] as [(String, BerryValue, any SQLDialect)])
    func excludedDeclaredTypesStayOutOfWhere(type: String, original: BerryValue, dialect: any SQLDialect) {
        var changeSet = ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"], catalogTypes: ["c": type])
        changeSet.stageUpdate(pk: ["id": .int(1)], column: "c", value: .int(9), original: original)
        #expect(changeSet.statements(dialect: dialect)[0].hasSuffix(" WHERE \(dialect.quoteIdentifier("id")) = 1"))
        #expect(changeSet.uncomparedColumns(dialect: dialect) == [0: ["c"]])
    }

    /// The key is in the WHERE already, and an edit staged twice compares
    /// with what was read, not with the value typed in between.
    @Test func aKeyColumnIsComparedOnceAndTheFirstOriginalStays() {
        var changeSet = ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"])
        changeSet.stageUpdate(pk: ["id": .int(1)], column: "ID", value: .int(2), original: .int(1))
        changeSet.stageUpdate(pk: ["id": .int(1)], column: "c", value: .text("b"), original: .text("a"))
        changeSet.stageUpdate(pk: ["id": .int(1)], column: "c", value: .text("d"), original: .text("b"))
        #expect(changeSet.statements(dialect: SQLiteDriver.dialect) == [
            #"UPDATE "t" SET "ID" = 2, "c" = 'd' WHERE "id" = 1 AND "c" = 'a'"#
        ])
    }

    /// MySQL and SQL Server name a result's column as the query spelled it,
    /// `SELECT NAME`, and the catalog as it was created. Where both spellings
    /// are columns, as PostgreSQL allows, each has its own type.
    @Test func theTypeIsFoundWhateverTheLetterCase() {
        var changeSet = ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"], catalogTypes: ["name": "varchar(9)"])
        changeSet.stageUpdate(pk: ["id": .int(1)], column: "NAME", value: .text("b"), original: .text("a"))
        #expect(changeSet.uncomparedColumns(dialect: MySQLDriver.dialect).isEmpty)

        var twoSpellings = ChangeSet(
            table: TableRef(name: "t"), pkColumns: ["id"], catalogTypes: ["name": "text", "NAME": "json"]
        )
        twoSpellings.stageUpdate(pk: ["id": .int(1)], column: "NAME", value: .text("b"), original: .text("a"))
        #expect(twoSpellings.uncomparedColumns(dialect: PostgresDriver.dialect) == [0: ["NAME"]])
    }

    // MARK: How many rows a statement changed

    /// A save on a scripted server whose row `(1, …)` reads back as `row`,
    /// nil when it is gone. The first value of `row` is the server's answer
    /// to whether the edited columns still hold what was read.
    private func save(
        _ changes: ChangeSet, driver: DriverID = .postgres, dialect: any SQLDialect = PostgresDriver.dialect,
        isProduction: Bool = false, replies: [RecordedConnection.Reply], row: [BerryValue]?
    ) async -> (result: Result<ChangeSet.Applied, any Error>, statements: [String]) {
        let read = RecordedConnection.Reply.rows(
            "SELECT", columns: ["berrydb_unchanged", "id", "name"], rows: row.map { [$0] } ?? []
        )
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(dialect.transactions), read] + replies
        )
        let session = Session(
            id: UUID(), profileID: nil, isProduction: isProduction, config: ConnectionConfig(driver: driver, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: dialect,
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        do {
            let authorization = try #require(await QueryService.authorize(
                changes.statements(dialect: dialect), on: session, presenter: RecordingPrompter(.typeExpectedName)
            ))
            return (.success(try await changes.apply(on: session, authorization: authorization)), connection.statementsWithoutProbe)
        } catch {
            return (.failure(error), connection.statementsWithoutProbe)
        }
    }

    /// A type both PostgreSQL's and MySQL's catalog name this way.
    private var rename: ChangeSet {
        var changes = ChangeSet(table: TableRef(name: "users"), pkColumns: ["id"], catalogTypes: ["name": "text"])
        changes.stageUpdate(pk: ["id": .int(1)], column: "name", value: .text("new"), original: .text("old"))
        return changes
    }

    private func reason(_ result: Result<ChangeSet.Applied, any Error>) -> RowConflictError.Reason? {
        guard case .failure(let error) = result else { return nil }
        return (error as? RowConflictError)?.reason
    }

    @Test func oneChangedRowNeedsNoFurtherRead() async throws {
        let (result, statements) = await save(rename, replies: [], row: nil)
        #expect(try result.get() == ChangeSet.Applied(statements: 1, alreadyDeleted: 0))
        #expect(statements.filter { $0.hasPrefix("SELECT") }.isEmpty)
    }

    /// Whether the server says 0 or nothing, a row that holds the new value
    /// was saved, by this statement or by another client.
    @Test(arguments: [0, nil] as [Int64?])
    func zeroRowsWithMatchingRowIsAccepted(rows: Int64?) async throws {
        let (result, statements) = await save(
            rename, replies: [.affects("UPDATE", rows: rows)], row: [.int(0), .int(1), .text("new")]
        )
        #expect(try result.get().statements == 1)
        #expect(statements.last == "COMMIT")
        #expect(statements.filter { $0.hasPrefix("SELECT") } == [
            #"SELECT CASE WHEN "name" = 'old' THEN 1 ELSE 0 END AS berrydb_unchanged, edited.* FROM "users" edited WHERE "id" = 1"#
        ])
    }

    /// MySQL reports 0 for a value it stores as it was, such as `1.004` in a
    /// column that keeps two decimals. Any other server changed nothing.
    @Test func zeroRowsWithAnUntouchedRowIsAcceptedOnMySQLOnly() async throws {
        let replies = [RecordedConnection.Reply.affects("UPDATE", rows: 0)]
        let untouched: [BerryValue] = [.int(1), .int(1), .text("old")]
        let mysql = await save(rename, driver: .mysql, dialect: MySQLDriver.dialect, replies: replies, row: untouched)
        #expect(try mysql.result.get().statements == 1)
        #expect(mysql.statements.last == "COMMIT")
        let postgres = await save(rename, replies: replies, row: untouched)
        #expect(reason(postgres.result) == .notUpdated)
        #expect(postgres.statements.last == "ROLLBACK")
    }

    @Test(arguments: [0, nil] as [Int64?])
    func zeroRowsWithoutRowRollsBack(rows: Int64?) async throws {
        let (result, statements) = await save(rename, replies: [.affects("UPDATE", rows: rows)], row: nil)
        #expect(reason(result) == .missing)
        #expect(statements.last == "ROLLBACK")
        #expect(!statements.contains("COMMIT"))
    }

    @Test func zeroRowsWithAnotherValueNamesTheChange() async throws {
        let (result, statements) = await save(
            rename, replies: [.affects("UPDATE", rows: 0)], row: [.int(0), .int(1), .text("theirs")]
        )
        #expect(reason(result) == .changed([.init(column: "name", read: .text("old"), current: .text("theirs"))]))
        #expect(statements.last == "ROLLBACK")
        guard case .failure(let error) = result else { return }
        #expect(error.localizedDescription.contains("id = 1"))
        #expect((error as? RowConflictError)?.current?.value(of: "name") == .text("theirs"))
    }

    /// The server sees a difference the app cannot, so it must not be
    /// reported as somebody's change.
    @Test func aDifferenceTheAppCannotSeeIsNamedAsSuch() async throws {
        let (result, _) = await save(
            rename, replies: [.affects("UPDATE", rows: 0)], row: [.int(0), .int(1), .text("old")]
        )
        #expect(reason(result) == .indistinguishable(columns: ["name"]))
    }

    @Test(arguments: ["UPDATE", "DELETE"])
    func moreThanOneRowRollsBack(verb: String) async throws {
        var changes = rename
        if verb == "DELETE" { changes.stageDelete(pk: ["id": .int(1)]) }
        let (result, statements) = await save(changes, replies: [.affects(verb, rows: 2)], row: nil)
        #expect(reason(result) == .keyNotUnique(rows: 2))
        #expect(statements.last == "ROLLBACK")
    }

    @Test func deleteOfAlreadyDeletedRowIsAccepted() async throws {
        var changes = rename
        changes.stageDelete(pk: ["id": .int(1)])
        let replies = [RecordedConnection.Reply.affects("DELETE", rows: 0)]
        let gone = await save(changes, replies: replies, row: nil)
        #expect(try gone.result.get() == ChangeSet.Applied(statements: 1, alreadyDeleted: 1))
        #expect(gone.statements.last == "COMMIT")

        let stillThere = await save(changes, replies: replies, row: [.int(1), .int(1), .text("old")])
        #expect(reason(stillThere.result) == .notDeleted)
        #expect(stillThere.statements.last == "ROLLBACK")

        // Without a count, a row that is gone was deleted by this statement.
        let unknown = await save(changes, replies: [.affects("DELETE", rows: nil)], row: nil)
        #expect(try unknown.result.get() == ChangeSet.Applied(statements: 1, alreadyDeleted: 0))
    }

    @Test func insertWithZeroRowsRollsBack() async throws {
        var changes = ChangeSet(table: TableRef(name: "users"), pkColumns: ["id"])
        changes.stageInsert(values: ["id": .int(1), "name": .text("new")])
        let replies = [RecordedConnection.Reply.affects("INSERT", rows: 0)]
        let refused = await save(changes, replies: replies, row: nil)
        #expect(reason(refused.result) == .notInserted)
        #expect(refused.statements.last == "ROLLBACK")

        // A trigger put it into a partition.
        let routed = await save(changes, replies: replies, row: [.int(1), .int(1), .text("new")])
        #expect(try routed.result.get().statements == 1)

        var unkeyed = ChangeSet(table: TableRef(name: "users"), pkColumns: ["id"])
        unkeyed.stageInsert(values: ["name": .text("new")])
        let unknown = await save(unkeyed, replies: replies, row: [.int(1), .int(1), .text("new")])
        #expect(reason(unknown.result) == .notInserted)
    }

    /// MySQL's read locks the row, which production asks about. The save was
    /// approved, and a question now would keep its transaction open.
    @Test func theReadOfARowIsCoveredByTheApprovalOfTheSave() async throws {
        let (result, statements) = await save(
            rename, driver: .mysql, dialect: MySQLDriver.dialect, isProduction: true,
            replies: [.affects("UPDATE", rows: 0)], row: [.int(1), .int(1), .text("old")]
        )
        #expect(try result.get().statements == 1)
        let read = try #require(statements.first { $0.hasPrefix("SELECT") })
        #expect(read.hasSuffix("FOR UPDATE"))

        let session = Session(
            id: UUID(), profileID: nil, isProduction: true, config: ConnectionConfig(driver: .mysql, name: "p"),
            connection: RecordedConnection(), capabilities: Capabilities(transactions: true),
            dialect: MySQLDriver.dialect, driverDisplayName: "p", tunnel: nil, recordHistory: false
        )
        let authorization = try #require(await QueryService.authorize(
            ["DELETE FROM t WHERE id = 1"], on: session, presenter: RecordingPrompter(.typeExpectedName)
        ))
        #expect(authorization.covering(rowCheck: "DELETE FROM t WHERE id = 2", driver: .mysql) == nil)
        #expect(authorization.covering(rowCheck: "SELECT 1; DELETE FROM t WHERE id = 2", driver: .mysql) == nil)
        authorization.finish()
        #expect(authorization.covering(rowCheck: read, driver: .mysql) == nil)
    }

    /// The connection is asked to count only the statements of the change
    /// set, and only after the gate let them through.
    @Test func countingRunnerGoesThroughQueryService() async throws {
        let connection = CountingConnection()
        func session(isProduction: Bool) -> Session {
            Session(
                id: UUID(), profileID: nil, isProduction: isProduction,
                config: ConnectionConfig(driver: .postgres, name: "counting"), connection: connection,
                capabilities: Capabilities(transactions: true), dialect: PostgresDriver.dialect,
                driverDisplayName: "Counting", tunnel: nil, recordHistory: false
            )
        }
        var changes = ChangeSet(
            table: TableRef(name: "users", catalog: "shop"), pkColumns: ["id"], catalogTypes: ["name": "text"]
        )
        changes.stageUpdate(pk: ["id": .int(1)], column: "name", value: .text("new"), original: .text("old"))
        let refused = session(isProduction: true)
        let approval = try #require(await QueryService.authorize(
            ["SELECT 1"], on: refused, presenter: RecordingPrompter(.typeExpectedName)
        ))
        await #expect(throws: DriverError.self) { try await changes.apply(on: refused, authorization: approval) }
        #expect(connection.counted.isEmpty)

        let applied = try await changes.apply(on: session(isProduction: false))
        #expect(applied.statements == 1)
        #expect(connection.counted.map(\.sql) == changes.statements(dialect: PostgresDriver.dialect))
        #expect(connection.counted.map(\.database) == ["shop"])
        #expect(!connection.executed.contains { $0.hasPrefix("UPDATE") })
        #expect(connection.executed.last == "COMMIT")
    }
}

/// Says how many rows a statement changed only when it is asked.
private actor CountingConnection: AffectedRowCounting, TransactionStateReporting {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var counted: [(sql: String, database: String?)] = []
        private var executed: [String] = []

        func count(_ sql: String, in database: String?) { lock.withLock { counted.append((sql, database)) } }
        func execute(_ sql: String) { lock.withLock { executed.append(sql) } }
        var allCounted: [(sql: String, database: String?)] { lock.withLock { counted } }
        var allExecuted: [String] { lock.withLock { executed } }
    }

    nonisolated let id = UUID()
    private nonisolated let log = Log()

    nonisolated var counted: [(sql: String, database: String?)] { log.allCounted }
    nonisolated var executed: [String] { log.allExecuted }

    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> {
        log.execute(sql)
        return Self.completed(rowsAffected: nil)
    }

    nonisolated func executeCountingRows(
        _ sql: String, in database: String?
    ) -> AsyncThrowingStream<ResultEvent, Error> {
        log.count(sql, in: database)
        return Self.completed(rowsAffected: 1)
    }

    private static func completed(rowsAffected: Int64?) -> AsyncThrowingStream<ResultEvent, Error> {
        AsyncThrowingStream {
            $0.yield(.complete(QueryStats(rowsAffected: rowsAffected, duration: .zero)))
            $0.finish()
        }
    }

    func serverTransactionState() -> ServerTransactionState { .none }
    nonisolated func cancelCurrentQuery() {}
    func setDatabase(_ name: String) {}
    nonisolated var introspector: any Introspector { RecordedConnection().introspector }
    func ping() -> Bool { true }
    func close() {}
}
