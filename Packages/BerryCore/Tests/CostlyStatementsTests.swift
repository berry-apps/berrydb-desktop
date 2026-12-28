import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Answers the statements of a record in order and keeps what was asked.
private actor ScriptedRecord: ActivityQuerying {
    private var answers: [Result<[[String: BerryValue]], DriverError>]
    private(set) var asked: [String] = []

    init(_ answers: Result<[[String: BerryValue]], DriverError>...) { self.answers = answers }

    func rows(_ statement: String) async throws -> ActivityRows {
        asked.append(statement)
        guard !answers.isEmpty else { throw DriverError.unsupported("nothing scripted") }
        let rows = try answers.removeFirst().get()
        let columns = Set(rows.flatMap(\.keys)).sorted()
        return ActivityRows(columns: columns, rows: rows.map { row in columns.map { row[$0] ?? .null } })
    }
}

@Suite("Costly statements")
struct CostlyStatementsTests {
    private static func dialect(_ driver: DriverID) -> any SQLDialect {
        switch driver {
        case .postgres: PostgresDialect()
        case .mysql: MySQLDialect()
        default: SQLServerDialect()
        }
    }

    private static func read(
        _ driver: DriverID, _ script: ScriptedRecord, order: StatementOrder = .total, isAscending: Bool = false
    ) async throws -> StatementReading {
        var request = StatementRequest(database: "shop")
        (request.order, request.isAscending) = (order, isAscending)
        let statistics = try #require(dialect(driver).statementStatistics)
        return try await CostlyStatementReader.read(statistics, request: request, driver: driver, from: script)
    }

    private static func refusal(_ code: Int32) -> DriverError { .queryFailed(message: "refused", code: code) }

    @Test func theListHasWhatTheServerCounted() async throws {
        let script = ScriptedRecord(
            .success([["state": .text("recording"), "schema_name": .text("tools"), "version": .text("1.10"), "login": .text("app")]]),
            .success([
                [
                    "id": .text("77"), "statement": .text("SELECT * FROM orders WHERE id = $1"), "db": .text("shop"), "login": .text("app"),
                    "runs": .int(5_000), "seconds": .double(12.5), "average": .double(0.0025), "row_total": .int(4_990),
                    "entries": .int(312), "since": .double(1_750_000_000),
                ],
                ["id": .text("78"), "statement": .text("SHOW TimeZone"), "runs": .int(3), "seconds": .double(0.1), "average": .double(0.03)],
            ])
        )
        guard case .listing(let listing) = try await Self.read(.postgres, script) else {
            Issue.record("no list")
            return
        }
        let first = try #require(listing.statements.first)
        #expect(first.runs == 5_000 && first.total == 12.5 && first.average == 0.0025 && first.rows == 4_990)
        #expect(listing.statements.map(\.isSystem) == [false, true])
        #expect(listing.statements[1].rows == nil)
        #expect(listing.available == 312)
        #expect(listing.since == Date(timeIntervalSince1970: 1_750_000_000))
        #expect(listing.missingPrivilege == nil && !listing.isPaused)
        let list = try #require(await script.asked.last)
        #expect(list.contains("\"tools\".pg_stat_statements_info"))
        #expect(list.contains("ORDER BY seconds DESC, id") && list.contains("LIMIT 100"))
    }

    @Test(arguments: [BerryValue.double(1e300), .double(.nan), .text("-inf")])
    func aNumberOfEntriesOutOfRangeIsLeftOut(entries: BerryValue) async throws {
        let script = ScriptedRecord(
            .success([["state": .text("recording")]]),
            .success([["id": .text("1"), "statement": .text("SELECT 1"), "runs": .int(1), "seconds": .double(1), "average": .double(1), "entries": entries]])
        )
        guard case .listing(let listing) = try await Self.read(.postgres, script) else {
            Issue.record("no list")
            return
        }
        #expect(listing.statements.count == 1 && listing.available == 0)
    }

    /// The first ones by another column can be ones that were not read.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver])
    func theServerSorts(driver: DriverID) throws {
        var request = StatementRequest(database: "shop")
        (request.order, request.isAscending, request.limit) = (.rows, true, 500)
        for list in try #require(Self.dialect(driver).statementStatistics).lists(request) {
            #expect(list.contains("ORDER BY row_total ASC, id"))
            #expect(list.contains("500"))
        }
    }

    @Test(arguments: [("1.7", "total_time", false), ("1.8", "total_exec_time", false), ("1.9", "total_exec_time", true), ("1.12", "total_exec_time", true)])
    func theColumnsFollowTheVersionOfTheExtension(version: String, column: String, hasPeriod: Bool) throws {
        var request = StatementRequest(database: "shop")
        request.version = version
        let list = try #require(PostgresDialect().statementStatistics?.lists(request).first)
        #expect(list.contains("s.\(column) "))
        #expect(list.contains("pg_stat_statements_info") == hasPeriod)
    }

    // MARK: Nothing to read

    @Test(arguments: [
        (DriverID.postgres, "not_loaded", StatementSourceState.notLoaded), (.postgres, "not_installed", .notInstalled),
        (.postgres, "off", .off), (.mysql, "off", .off), (.sqlserver, "off", .off), (.sqlserver, "system_database", .systemDatabase),
    ])
    func aMissingRecordIsNamedAndNothingElseIsAsked(driver: DriverID, answer: String, state: StatementSourceState) async throws {
        let script = ScriptedRecord(.success([["state": .text(answer)]]))
        guard case .missing(let missing) = try await Self.read(driver, script) else {
            Issue.record("a list")
            return
        }
        #expect(missing.state == state && missing.database == "shop")
        #expect(await script.asked.count == 1)
    }

    /// The statements that turn a record on are for its owner to run.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver])
    func whatIsAskedOnlyReads(driver: DriverID) throws {
        let statistics = try #require(Self.dialect(driver).statementStatistics)
        for statement in statistics.checks("shop") + statistics.lists(StatementRequest(database: "shop")) {
            #expect(DangerGuard.classify(statement, driver: driver).allSatisfy { $0.effect == .read }, "\(statement)")
            #expect(SQLReadProof.isPortablyReadOnly(statement, driver: driver) || driver == .sqlserver, "\(statement)")
        }
        if case .stored(_, let plan) = statistics.plan {
            let statement = try #require(plan("0x0A1B", "shop"))
            #expect(DangerGuard.classify(statement, driver: driver).allSatisfy { $0.effect == .read })
            #expect(plan("0x0A1B; DROP TABLE t", "shop") == nil)
        }
    }

    @Test(arguments: [(DriverID.mysql, Int32(1142), "SELECT ON performance_schema.*"), (.sqlserver, 297, "VIEW DATABASE STATE")])
    func aRefusedReadNamesThePrivilege(driver: DriverID, code: Int32, privilege: String) async throws {
        let script = ScriptedRecord(.success([["state": .text("recording"), "login": .text("app")]]), .failure(Self.refusal(code)))
        guard case .missing(let missing) = try await Self.read(driver, script) else {
            Issue.record("a list")
            return
        }
        #expect(missing.state == .needsPrivilege && missing.privilege == privilege && missing.login == "app")
    }

    @Test func aListWithoutTheStatementsOfOthersNamesThePrivilege() async throws {
        let script = ScriptedRecord(
            .success([["state": .text("recording"), "login": .text("app"), "view_needs": .text("pg_read_all_stats"), "version": .text("1.10")]]),
            .success([])
        )
        guard case .listing(let listing) = try await Self.read(.postgres, script) else {
            Issue.record("no list")
            return
        }
        #expect(listing.missingPrivilege == "pg_read_all_stats" && listing.login == "app")
        #expect(listing.available == 0 && listing.since == nil)
    }

    /// It is read-only also in a database that is, where more room helps nobody.
    @Test(arguments: [(Int64(1), true), (0, false)])
    func aRecordWithoutRoomIsToldFromOneThatIsReadOnly(answer: Int64, isFull: Bool) async throws {
        let script = ScriptedRecord(.success([["state": .text("paused"), "is_full": .int(answer)]]), .success([]))
        guard case .listing(let listing) = try await Self.read(.sqlserver, script) else {
            Issue.record("no list")
            return
        }
        #expect(listing.isPaused && listing.isFull == isFull)
    }

    /// MariaDB has no column with a sample.
    /// MySQL sorts numbers that change meanwhile.
    @Test(arguments: [(true, ["4", "1", "3", "2"]), (false, ["2", "1", "3", "4"])])
    func aListThatChangedWhileItWasSortedIsPutInOrder(isAscending: Bool, expected: [String]) async throws {
        let runs = [("1", 8), ("2", 9), ("3", 8), ("4", 7)]
        let isRecording: [[String: BerryValue]] = [["state": .text("recording")]]
        let script = ScriptedRecord(.success(isRecording), .success(isRecording), .success(runs.map { id, count in
            ["id": .text(id), "statement": .text("SELECT \(id)"), "runs": .int(Int64(count))]
        }))
        guard case .listing(let listing) = try await Self.read(.mysql, script, order: .runs, isAscending: isAscending) else {
            Issue.record("no list")
            return
        }
        #expect(listing.statements.map(\.key) == expected && listing.statements.map(\.id) == [0, 1, 2, 3])
    }

    @Test func aListTheServerDoesNotKnowIsFollowedByTheNextOne() async throws {
        let script = ScriptedRecord(
            .success([["state": .text("recording")]]), .success([["state": .text("recording")]]), .failure(Self.refusal(1054)),
            .success([["id": .text("a"), "statement": .text("SELECT ?")]])
        )
        guard case .listing(let listing) = try await Self.read(.mysql, script) else {
            Issue.record("no list")
            return
        }
        #expect(listing.statements.map(\.text) == ["SELECT ?"])
        #expect(await script.asked.count == 4)
    }

    /// Its numbers come in every row and are no statement of the list.
    @Test func whatTheServerDidNotKeepApartIsNoStatement() async throws {
        let rest: [String: BerryValue] = ["rest_runs": .decimal("1200"), "rest_seconds": .double(3.5), "rest_rows": .decimal("40")]
        let rows = ["a", "b"].map { id in
            rest.merging(["id": .text(id), "statement": .text("SELECT ?"), "runs": .int(1)]) { $1 }
        }
        let isRecording: [[String: BerryValue]] = [["state": .text("recording")]]
        guard case .listing(let listing) = try await Self.read(
            .mysql, ScriptedRecord(.success(isRecording), .success(isRecording), .success(rows))
        ) else {
            Issue.record("no list")
            return
        }
        #expect(listing.statements.map(\.key) == ["a", "b"])
        #expect(listing.remainder == StatementRemainder(runs: 1_200, total: 3.5, rows: 40))
    }

    /// The sum of no rows is NULL, and an emptied record keeps its row.
    @Test(arguments: [BerryValue.null, .decimal("0")])
    func aServerThatKeptAllApartHasNoRemainder(runs: BerryValue) async throws {
        let isRecording: [[String: BerryValue]] = [["state": .text("recording")]]
        let script = ScriptedRecord(.success(isRecording), .success(isRecording), .success([
            ["id": .text("a"), "statement": .text("SELECT ?"), "runs": .int(1), "rest_runs": runs, "rest_seconds": .null, "rest_rows": .null],
        ]))
        guard case .listing(let listing) = try await Self.read(.mysql, script) else {
            Issue.record("no list")
            return
        }
        #expect(listing.statements.count == 1 && listing.remainder == nil)
    }

    /// A server before SQL Server 2016 has no such view.
    @Test func aServerWithoutTheRecordIsTooOld() async throws {
        guard case .missing(let missing) = try await Self.read(.sqlserver, ScriptedRecord(.failure(Self.refusal(208)))) else {
            Issue.record("a list")
            return
        }
        #expect(missing.state == .needsNewerServer)
    }

    @Test func anotherErrorIsTheServers() async {
        await #expect(throws: DriverError.self) {
            try await Self.read(.mysql, ScriptedRecord(.failure(Self.refusal(1205))))
        }
    }

    @Test func enginesWithoutARecordHaveNone() {
        #expect(SQLiteDialect().statementStatistics == nil)
        #expect(TestSQLDialect().statementStatistics == nil)
    }

    // MARK: Texts

    @Test(arguments: [
        // SQL Server keeps each text as it was sent.
        (DriverID.sqlserver, "SELECT * FROM o WHERE mail = N'ann@example.com' AND n > 42", "SELECT * FROM o WHERE mail = ? AND n > ?"),
        (.sqlserver, "(@1 int,@2 varchar(8000))SELECT a FROM o WHERE b=@1 AND c=@2", "SELECT a FROM o WHERE b=@1 AND c=@2"),
        // PostgreSQL does not take the values out of every statement.
        (.postgres, "SELECT * FROM p WHERE card = 4111111111111111 AND mail = 'ann@example.com'", "SELECT * FROM p WHERE card = ? AND mail = ?"),
        (.postgres, "COMMENT ON TABLE n IS N'the orders'", "COMMENT ON TABLE n IS ?"),
        (.postgres, "ALTER ROLE app PASSWORD 'opensesame'", "ALTER ROLE app PASSWORD ?"),
        (.postgres, "DECLARE c CURSOR FOR SELECT a1 FROM o WHERE card = 4111 AND b > 1_000.5", "DECLARE c CURSOR FOR SELECT a1 FROM o WHERE card = ? AND b > ?"),
        (.postgres, "CALL pay($1, 42)", "CALL pay($1, ?)"),
        (.postgres, "SET app.token = abcdef", "SET app.token = ?"),
        (.postgres, "ALTER ROLE app SET search_path TO ann, \"Ann\", 'x'", "ALTER ROLE app SET search_path TO ?, ?, ?"),
        (.postgres, "UPDATE o SET a = b, c = d WHERE e = 1", "UPDATE o SET a = b, c = d WHERE e = ?"),
        (.postgres, "SELECT a::numeric(10,2) FROM o WHERE b = $1 LIMIT $2", "SELECT a::numeric(?,?) FROM o WHERE b = $1 LIMIT $2"),
        // MySQL puts a space on both sides of every token.
        (.mysql, "SELECT COUNT ( * ) , `a` . `b` FROM `s` . `a` WHERE `b` IN (...)", "SELECT COUNT(*), `a`.`b` FROM `s`.`a` WHERE `b` IN (...)"),
        (.mysql, "SELECT `a` FROM `t` WHERE `b` = ? ;", "SELECT `a` FROM `t` WHERE `b` = ?;"),
    ])
    func aTextIsListedWithoutValues(driver: DriverID, sent: String, listed: String) {
        #expect(ListedStatementText.withoutValues(sent, driver: driver) == listed)
    }

    /// The lexer reads most of these values as several tokens.
    @Test(arguments: [
        ("token = 0x0200A1B2C3", "token = ?"), ("a > 1.5", "a > ?"), ("a > 1.5e-3 AND b = 2E10", "a > ? AND b = ?"),
        ("a = .5 OR a = 1.", "a = ? OR a = ?"), ("c = $12.50", "c = $?"),
        // What is no value stays.
        ("t1.a = 5", "t1.a = ?"), ("n = n'x' AND n LIKE'a%'", "n = ? AND n LIKE?"), ("t1.a=1AND t1.b2 = 7-3", "t1.a=?AND t1.b2 = ?-?"), ("a = CASE b WHEN 1THEN 0ELSE 2END", "a = CASE b WHEN ?THEN ?ELSE ?END"),
    ])
    func aValueOfSQLServerIsLeftOutWhole(sent: String, listed: String) {
        let text = ListedStatementText.withoutValues("SELECT a FROM t1 WHERE " + sent, driver: .sqlserver)
        #expect(text == "SELECT a FROM t1 WHERE " + listed)
    }

    /// SQL Server reads `"a"` as text in a session with QUOTED_IDENTIFIER off.
    @Test(arguments: [(Int64(1), "\"mail\" = \"ann@example.com\" AND [a b] = ?"), (0, "? = ? AND [a b] = ?")])
    func whatQuotesMeanIsUpToTheSession(quotesAreNames: Int64, listed: String) async throws {
        let sent = "SELECT a FROM o WHERE \"mail\" = \"ann@example.com\" AND [a b] = 1"
        let script = ScriptedRecord(
            .success([["state": .text("recording")]]),
            .success([["id": .text("0x0A"), "statement": .text(sent), "quotes_are_names": .int(quotesAreNames)]])
        )
        guard case .listing(let listing) = try await Self.read(.sqlserver, script) else {
            Issue.record("no list")
            return
        }
        #expect(listing.statements.map(\.text) == ["SELECT a FROM o WHERE " + listed])
    }

    /// Whatever is in it: a name has neither a digit nor a quote.
    @Test(arguments: [DriverID.postgres, .sqlserver])
    func commentsAreLeftOut(driver: DriverID) {
        let sent = "SELECT a /* for ann, token abcdef */ FROM o -- of the shop\nWHERE b/**/IS NULL -- ann"
        #expect(ListedStatementText.withoutValues(sent, driver: driver) == "SELECT a FROM o\nWHERE b IS NULL")
    }

    @Test(arguments: [
        (DriverID.postgres, "SELECT * FROM pg_catalog.pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace"),
        (.postgres, "SELECT version()"), (.postgres, "SET application_name = $1"), (.postgres, "EXPLAIN (FORMAT JSON) SELECT * FROM orders"),
        (.postgres, "WITH a AS (SELECT oid FROM pg_class) SELECT * FROM a, pg_index i"),
        (.mysql, "SELECT `TABLE_NAME` FROM `information_schema`.`TABLES`"), (.mysql, "SHOW VARIABLES LIKE ?"),
        (.sqlserver, "SELECT name FROM [shop].sys.objects WHERE type = ?"), (.sqlserver, "SELECT TABLE_NAME FROM INFORMATION_SCHEMA.TABLES"),
        (.postgres, "SELECT relname FROM \"pg_catalog\".\"pg_class\""), (.postgres, "SELECT numbackends FROM pg_stat_database"),
        (.mysql, "SET STATEMENT `max_statement_time` = ? FOR SELECT `a` FROM `information_schema`.`TABLES`"),
        (.postgres, "SELECT pg_cancel_backend(pid) FROM pg_stat_activity WHERE pid = $1 AND (state = $2 OR length(query) > $3)"),
        (.postgres, "SELECT * FROM ((SELECT oid FROM pg_class) UNION (VALUES ($1), ($2))) a, (pg_type t JOIN pg_enum e ON e.enumtypid = t.oid)"),
        (.postgres, "SELECT s.name::text, current_setting($1) FROM (SELECT $2) one LEFT JOIN unnest(current_schemas($3)) WITH ORDINALITY s(name, position) ON $4"),
        (.postgres, "SELECT count(*) FROM generate_series($1, $2) AS place WHERE ($3::numeric ^ -place)::money <> $4::money"),
        (.postgres, "SELECT (WITH RECURSIVE base(oid, next) AS (SELECT b.oid, b.typbasetype FROM pg_type b) SELECT base.oid FROM base) FROM pg_class"),
        (.mysql, "SELECT `LAST_INSERT_ID` ( )"), (.postgres, "RESET search_path"), (.mysql, "SET NAMES utf8mb4"),
        (.mysql, "SET `time_zone` = COALESCE ( @`berry_time_zone` , @@SESSION . `time_zone` )"),
        (.mysql, "SET STATEMENT `max_statement_time` = ? FOR SHOW TABLES"),
        (.mysql, "SELECT ? AS `off` FROM DUAL WHERE @@`performance_schema` = ?"),
        (.mysql, "SELECT (SELECT COUNT(*) FROM (SELECT CAST(? AS DATETIME(?)) AS `moment`) AS `shown` WHERE `moment` IN (`FROM_UNIXTIME`(`UNIX_TIMESTAMP`(`moment`) - ?)))"),
        (.sqlserver, "SELECT CONVERT(nvarchar(?), DB_NAME()), CASE WHEN IS_SRVROLEMEMBER(?) = ? OR USER_ID() = ? THEN ? ELSE ? END"),
        (.sqlserver, "SELECT id FROM (VALUES (OBJECT_ID(?))) v(id) WHERE id IS NOT NULL"),
    ])
    func statementsAboutTheServerItselfAreItsOwn(driver: DriverID, text: String) {
        #expect(ListedStatementText.isSystem(text, driver: driver), "\(text)")
    }

    /// What the list itself sends, and how other reads of BerryDB are built.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver])
    func theReadsOfTheListAreItsOwn(driver: DriverID) throws {
        let statistics = try #require(Self.dialect(driver).statementStatistics)
        for statement in statistics.checks("shop") + statistics.lists(StatementRequest(database: "shop")) {
            #expect(ListedStatementText.isSystem(ListedStatementText.withoutValues(statement, driver: driver), driver: driver), "\(statement)")
        }
    }

    /// The reads of the list of sessions are hidden as well.
    @Test func theReadsOfTheSessionsAreTheServersOwn() throws {
        let dialect = MySQLDialect()
        let activity = try #require(dialect.activity), current = try #require(activity.current)
        for statement in [activity.access, current.sql, current.limited.sql] {
            #expect(ListedStatementText.isSystem(ListedStatementText.withoutValues(statement, driver: .mysql), driver: .mysql), "\(statement)")
        }
    }

    @Test(arguments: [
        "SELECT format_type(a.atttypid, a.atttypmod), pg_catalog.pg_get_expr(d.adbin, d.adrelid) FROM pg_attribute a LEFT JOIN pg_attrdef d ON true",
        "SELECT a.attname FROM pg_index i CROSS JOIN LATERAL unnest(i.indkey) WITH ORDINALITY AS k(attnum, ord) JOIN pg_attribute a ON a.attnum = k.attnum",
        "WITH t (oid) AS (SELECT oid FROM pg_class WHERE relkind IN ($1, $2)) SELECT count(*) FILTER (WHERE oid > $3) FROM t",
    ])
    func aReadOfTheCatalogMayCallFunctionsOfTheServer(text: String) {
        #expect(ListedStatementText.isSystem(text, driver: .postgres), "\(text)")
    }

    @Test(arguments: [
        (DriverID.postgres, "BEGIN READ ONLY"), (.postgres, "SAVEPOINT berrydb_state"), (.postgres, "RELEASE SAVEPOINT berrydb_columns"),
        (.postgres, "ROLLBACK TO SAVEPOINT berrydb_plan_0a1b2c3d"), (.postgres, "DEALLOCATE berrydb_plan_0a1b2c3d"),
        (.mysql, "START TRANSACTION READ ONLY"), (.mysql, "SAVEPOINT `berrydb_state`"),
        (.mysql, "COMMIT AND NO CHAIN NO RELEASE"), (.mysql, "ROLLBACK AND NO CHAIN NO RELEASE"),
        (.mysql, "PREPARE `berrydb_plan` FROM @`berrydb_statement`"), (.mysql, "EXECUTE `berrydb_plan` USING @`berrydb_value_1`"),
        (.mysql, "DEALLOCATE PREPARE `berrydb_plan`"), (.mysql, "KILL QUERY ?"), (.mysql, "DO ?"),
        (.postgres, "SELECT pg_cancel_backend($1)"),
        (.postgres, "SELECT * FROM (SELECT * FROM orders WHERE id = $1\n) AS berrydb_rows LIMIT $2"),
    ])
    func theTransactionsBerryDBReadsInAreItsOwn(driver: DriverID, text: String) {
        #expect(ListedStatementText.isSystem(text, driver: driver), "\(text)")
    }

    /// PostgreSQL counts no work for these, whoever sends them, and from 17 on
    /// it does not keep the names in them.
    @Test(arguments: [
        "BEGIN", "BEGIN ISOLATION LEVEL SERIALIZABLE READ ONLY", "START TRANSACTION", "COMMIT", "END", "ROLLBACK", "ABORT", "SAVEPOINT $1",
        "SAVEPOINT s1", "RELEASE SAVEPOINT $1", "RELEASE $1", "ROLLBACK TO SAVEPOINT $1", "DEALLOCATE $1", "DEALLOCATE ALL",
    ])
    func aTransactionOfPostgresHasNoWorkToShow(text: String) {
        #expect(ListedStatementText.isSystem(text, driver: .postgres), "\(text)")
    }

    /// Their time can matter, and any client sends them.
    @Test(arguments: [
        (DriverID.postgres, "COMMIT PREPARED $1"), (.postgres, "ROLLBACK PREPARED $1"), (.postgres, "PREPARE TRANSACTION $1"),
        (.mysql, "COMMIT"), (.mysql, "ROLLBACK"), (.mysql, "COMMIT AND CHAIN"), (.mysql, "START TRANSACTION"), (.mysql, "SAVEPOINT `s1`"),
        (.mysql, "EXECUTE `s1`"), (.mysql, "EXECUTE `berrydb_measured` USING @`berrydb_value_1`"),
        (.postgres, "PREPARE berrydb_plan_0a1b2c3d AS SELECT * FROM orders WHERE id = $1"), (.mysql, "DO `SLEEP` (?)"),
        // The statement of the user, with some columns as text.
        (.postgres, "SELECT id, total::text FROM (SELECT * FROM orders\n) AS berrydb_rows(id, total)"),
    ])
    func theTransactionsOfOthersAreShown(driver: DriverID, text: String) {
        #expect(!ListedStatementText.isSystem(text, driver: driver), "\(text)")
    }

    /// MySQL counts the runs of an application and of BerryDB as one
    /// statement, and the sample can be BerryDB's.
    @Test(arguments: [SideConnectionPurpose.metadata.applicationName, SideConnectionPurpose.plan.readOnlyApplicationName])
    func aStatementOfAnApplicationIsShownAfterBerryDBRanItToo(name: String) async throws {
        let script = ScriptedRecord(
            .success([["state": .text("recording")]]), .success([["state": .text("recording")]]),
            .success([[
                "id": .text("a"), "statement": .text("SELECT COUNT ( * ) FROM `orders`"), "sample": .text("/* \(name) */ SELECT COUNT(*) FROM orders"),
            ]])
        )
        guard case .listing(let listing) = try await Self.read(.mysql, script) else {
            Issue.record("no list")
            return
        }
        #expect(listing.statements.map(\.isSystem) == [false])
    }

    @Test(arguments: [
        (DriverID.postgres, "SELECT * FROM orders"), (.postgres, "SELECT * FROM pg_class c, orders o"),
        (.postgres, "SELECT EXTRACT(year FROM day) FROM orders"), (.postgres, "SELECT refresh_totals()"), (.postgres, "SELECT shop.version()"),
        (.postgres, "SELECT a FROM pg_class WHERE EXISTS (SELECT 1 FROM orders)"), (.postgres, "EXPLAIN ANALYZE SELECT * FROM orders"),
        (.postgres, "WITH d AS (DELETE FROM orders RETURNING *) SELECT * FROM d"), (.mysql, "UPDATE `mysql`.`user` SET `a` = ?"),
        (.mysql, "SELECT ?, `a` FROM `sys_log`"), (.sqlserver, "SELECT * FROM dbo.sys_orders"),
        (.postgres, "SELECT count(*) FROM generate_series($1, $2)"), (.mysql, "SELECT `build_report` ( ) FROM DUAL"),
        (.sqlserver, "SELECT dbo.build_report(?)"), (.postgres, "SELECT (WITH a AS (SELECT oid FROM pg_class) SELECT oid FROM a) FROM orders"),
        (.postgres, "SELECT pg_advisory_lock($1)"), (.postgres, "SELECT pg_sleep($1)"), (.postgres, "SELECT build_report() FROM pg_class"),
        (.postgres, "SELECT (oid::bigint).pg_advisory_lock FROM pg_class"), (.postgres, "SELECT ($1).pg_sleep"),
        (.postgres, "SELECT a.pg_sleep FROM pg_class, abs($1) AS a"), (.postgres, #"SELECT ($1).U&"rebuild" FROM pg_class"#),
        (.postgres, "SELECT pg_advisory_lock(oid::bigint) FROM pg_class"), (.postgres, "SELECT shop.length(relname) FROM pg_class"),
        (.postgres, "WITH a AS (SELECT oid FROM pg_class) SELECT oid, build_report() FROM a"), (.postgres, "SELECT * FROM build_rows($1), pg_class"), (.mysql, "SELECT `build_report` ( )"), (.mysql, "SELECT `GET_LOCK` (...)"),
        (.mysql, "SELECT `build_report` ( ) FROM `information_schema` . `TABLES`"), (.sqlserver, "SELECT dbo.build_report(name) FROM sys.objects"),
        (.sqlserver, "SELECT name FROM sys.objects o JOIN orders (NOLOCK) ON 1 = 1"),
        (.postgres, "SELECT \"pg_search_documents\".* FROM \"pg_search_documents\" WHERE \"searchable_id\" = $1"),
        (.postgres, "SELECT * FROM shop.pg_orders"), (.postgres, "SELECT * FROM shop.pg_class"), (.postgres, "SELECT * FROM mysql.orders"),
        (.postgres, "SELECT * FROM sys.orders"), (.postgres, "SELECT * FROM \"PG_CLASS\""), (.sqlserver, "SELECT * FROM mysql.dbo.orders"),
        (.sqlserver, "SELECT * FROM sys.dbo.orders"), (.sqlserver, "SELECT * FROM pg_catalog.orders"), (.mysql, "SELECT * FROM `pg_class`"),
        (.postgres, "SELECT pg_rebuild(oid) FROM pg_class"), (.postgres, "SELECT sys.rebuild(oid) FROM pg_class"),
        (.postgres, "SELECT query, calls FROM public.pg_stat_statements"),
        (.mysql, "SET @`total` = `rebuild_totals` ( ? )"), (.mysql, "SET STATEMENT `max_statement_time` = ? FOR CALL `rebuild` ( )"),
        (.mysql, "SET PASSWORD FOR `app` = ?"), (.postgres, "SET CONSTRAINTS ALL IMMEDIATE"), (.mysql, "RESET BINARY LOGS AND GTIDS"),
        (.sqlserver, "SELECT NEXT VALUE FOR dbo.order_numbers"), (.mysql, "SELECT NEXT VALUE FOR `order_numbers`"),
        (.mysql, "SELECT `order_numbers` . `NEXTVAL`"), (.mysql, "SET @a = NEXT VALUE FOR `order_numbers`"),
        (.postgres, "SELECT nextval($1)"), (.postgres, "SELECT currval(pg_get_serial_sequence($1, $2))"),
        (.postgres, "EXPLAIN (FORMAT JSON, COSTS true, VERBOSE true, BUFFERS true, ANALYZE) SELECT * FROM orders"),
        (.postgres, "EXPLAIN ANALYSE SELECT * FROM orders"),
        (.postgres, "SELECT build_report(place, money) FROM generate_series($1, $2) AS place"),
        (.mysql, "SELECT * FROM ( `orders` ) WHERE `status` = ?"), (.mysql, "SELECT * FROM ( `information_schema` . `TABLES` , `orders` )"),
        (.mysql, "SELECT * FROM ( ( SELECT ? ) `a` , `orders` )"), (.mysql, "SELECT * FROM `information_schema` . `TABLES` STRAIGHT_JOIN `orders`"),
        (.postgres, "SELECT * FROM (orders JOIN lines USING (id))"), (.postgres, "SELECT * FROM (TABLE orders) t"),
        (.postgres, "SELECT oid FROM pg_class UNION TABLE orders"),
        (.postgres, "SELECT * FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace, orders"),
        (.postgres, "WITH orders AS (SELECT * FROM orders WHERE id = $1) SELECT count(*) FROM orders"),
        (.mysql, "SET @a = (SELECT MAX(`id`) FROM `orders`)"), (.mysql, "SET STATEMENT `max_statement_time` = ? FOR UPDATE `orders` SET `a` = ?"),
    ])
    func aStatementThatReadsTheUsersTablesIsShown(driver: DriverID, text: String) {
        #expect(!ListedStatementText.isSystem(text, driver: driver), "\(text)")
    }

    // MARK: Plans

    private func planned(
        _ driver: DriverID, _ statement: CostlyStatement, version: String? = nil
    ) async throws -> (RawPlan, RecordedConnection) {
        let connection = RecordedConnection()
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: driver, name: "t", host: "h", database: "shop"), connection: connection,
            capabilities: Capabilities(explain: true), dialect: Self.dialect(driver), driverDisplayName: "Recorded", tunnel: nil,
            recordHistory: false
        )
        let reader = CostlyStatementReader(connections: MetadataConnections(purpose: .monitor), router: PlanRouter.unhurried())
        let listing = StatementListing(
            statements: [statement], available: 1, since: nil, isPaused: false, isFull: false, missingPrivilege: nil, login: nil,
            request: StatementRequest(database: "shop"), readAt: Date()
        )
        return (try await reader.plan(of: statement, in: listing, on: session), connection)
    }

    private static func statement(_ text: String, source: String? = nil, isCut: Bool = false) -> CostlyStatement {
        CostlyStatement(
            id: 0, key: "1", text: text, source: source ?? text, isSourceCut: isCut, database: "shop", login: nil, runs: 1, total: 1,
            average: 1, rows: nil, isSystem: false
        )
    }

    /// Before the server is asked anything.
    @Test(arguments: [
        (statement("SELECT * FROM t WHERE a = ?"), StatementPlanRefused.lacksValues),
        (statement("SELECT * FROM t WHERE a = ?", source: "SELECT * FROM t WHERE a = 'x", isCut: true), .cutOff),
        (statement("CREATE TABLE t (a int)"), .noPlan), (statement("REFRESH TABLES t"), .noPlan), (statement("COMMIT"), .noPlan),
    ])
    func aStatementWithoutAPlanIsNotAskedAbout(statement: CostlyStatement, reason: StatementPlanRefused) async {
        await #expect(throws: reason) { _ = try await planned(.mysql, statement) }
    }

    /// MySQL refuses the plan of a write in a read-only transaction, with
    /// words about a transaction that the user never opened.
    @Test(arguments: [
        "UPDATE t SET a = 1 WHERE id = 7", "INSERT INTO t VALUES (1)", "DELETE FROM t WHERE id = 7", "SELECT * FROM t FOR UPDATE",
        "SELECT /*!80000 1, */ 2",
    ])
    func aWriteOfMySQLIsNotAskedAboutHere(sample: String) async {
        await #expect(throws: SidePlanRefused.statement) {
            _ = try await planned(.mysql, Self.statement("UPDATE `t` SET `a` = ?", source: sample))
        }
    }
}
