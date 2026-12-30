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

private func column(_ name: String, _ type: String, exact: String? = nil) -> ColumnInfo {
    ColumnInfo(name: name, declaredType: type, isNullable: true, defaultValue: nil, isPrimaryKey: false, exactType: exact)
}

@Suite("Search of rows", .timeLimit(.minutes(5)))
struct RowSearchTests {
    private static func search(_ columns: [ColumnInfo], sortedBy: [String] = ["id"]) -> RowSearch {
        RowSearch(TableRef(name: "t"), columns: columns, showing: ["id"], sortedBy: sortedBy)
    }

    /// The condition on a column `c` of `type`, and what is sent for it.
    private static func condition(
        _ match: RowSearch.Match, _ type: String, exact: String? = nil, _ driver: DriverID
    ) throws -> (text: String, sent: [SQLParameter])? {
        let search = Self.search([column("c", type, exact: exact)])
        guard let statement = search.statement(match, in: ["c"], atMost: 20, dialect: driver.testDialect, driver: driver) else { return nil }
        let start = try #require(statement.sql.range(of: " WHERE ")), end = try #require(statement.sql.range(of: " ORDER BY "))
        return (String(statement.sql[start.upperBound..<end.lowerBound]), statement.parameters)
    }

    /// The conversion is always on the side of the parameter.
    @Test(arguments: [
        (.postgres, "bigint", "12", #""c" = $1"#, .int(12)),
        (.postgres, "numeric(10,2)", "1.50", #""c" = $1"#, .text("1.50")),
        (.postgres, "character(5)", "ab", #""c" = $1"#, .text("ab")),
        (.postgres, "uuid", "A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11", #""c" = $1"#, .text("A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11")),
        (.mysql, "int", "12", "`c` = ?", .int(12)),
        (.mysql, "varchar(20)", "12", "`c` = ?", .text("12")),
        (.mysql, "decimal(10,2)", "1.5", "`c` = CAST(? AS DECIMAL(10, 2))", .text("1.5")),
        (.mysql, "bigint unsigned", "18446744073709551615", "`c` = CAST(CAST(? AS CHAR) AS UNSIGNED)", .text("18446744073709551615")),
        (.sqlite, "INTEGER", "12", #""c" = ?1"#, .int(12)),
        (.sqlite, "TEXT", "12", #""c" = ?1"#, .text("12")),
        (.sqlserver, "int", "12", "[c] = CAST(@p1 AS int)", .int(12)),
        (.sqlserver, "money", "1.5e1", "[c] = CAST(@p1 AS money)", .text("15")),
        (.sqlserver, "varchar", "ann", "[c] = CAST(@p1 AS varchar(3))", .text("ann")),
        (.sqlserver, "varchar", "", "[c] = CAST(@p1 AS varchar(1))", .text("")),
        (.sqlserver, "varchar", "\u{1EA1}", "[c] = @p1 COLLATE Latin1_General_100_BIN2", .text("\u{1EA1}")),
        (.sqlserver, "nvarchar", "\u{1EA1}", "[c] = @p1", .text("\u{1EA1}")),
    ] as [(DriverID, String, String, String, SQLParameter)])
    func aTypedTextIsAParameter(driver: DriverID, type: String, typed: String, text: String, sent: SQLParameter) throws {
        let found = try #require(try Self.condition(.equal(typed), type, driver))
        #expect(found.text == text)
        #expect(found.sent == [sent])
    }

    /// The types a key can have, each with a text that its column can hold.
    private static let keys: [(DriverID, [(type: String, exact: String?, typed: String)])] = [
        (.postgres, [
            ("smallint", nil, "7"), ("integer", nil, "-7"), ("bigint", nil, "9223372036854775807"), ("numeric", nil, "12.50"),
            ("numeric(10,2)", nil, "12.5"), ("double precision", nil, "0.1"), ("real", nil, "1.23"), ("text", nil, "ann"),
            ("character varying(20)", nil, "ann"), ("character(5)", nil, "ann"), ("boolean", nil, "true"), ("date", nil, "2024-02-29"),
            ("uuid", nil, "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"), ("time without time zone", nil, "10:00:00"),
            ("timestamp without time zone", nil, "2024-02-29 10:00:00"), ("timestamp with time zone", nil, "2024-02-29 10:00:00+00"),
        ]),
        (.mysql, [
            ("tinyint", nil, "7"), ("smallint", nil, "7"), ("mediumint", nil, "7"), ("int", nil, "-7"), ("bigint", nil, "7"),
            ("bigint unsigned", nil, "18446744073709551615"), ("decimal(10,2)", nil, "12.5"), ("double", nil, "0.1"), ("float", nil, "0.5"),
            ("char(5)", nil, "ann"), ("varchar(20)", nil, "ann"), ("text", nil, "ann"), ("enum('a','b')", nil, "a"), ("year", nil, "2024"),
            ("date", nil, "2024-02-29"), ("time", nil, "10:00:00"), ("datetime", nil, "2024-02-29 10:00:00"),
            ("timestamp", nil, "2024-02-29 10:00:00"),
        ]),
        (.sqlserver, [
            ("tinyint", "tinyint", "7"), ("smallint", "smallint", "7"), ("int", "int", "-7"), ("bigint", "bigint", "7"),
            ("decimal", "decimal(10, 2)", "12.5"), ("numeric", "numeric(38, 0)", String(repeating: "9", count: 38)),
            ("money", "money", "12.5"), ("smallmoney", "smallmoney", "12.5"), ("float", "float", "0.1"), ("real", "real", "0.5"),
            ("char", "char(5)", "ann"), ("varchar", "varchar(20)", "ann"), ("nchar", "nchar(5)", "ann"), ("nvarchar", "nvarchar(20)", "ann"),
            ("uniqueidentifier", "uniqueidentifier", "A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11"), ("bit", "bit", "1"),
            ("date", "date", "2024-02-29"), ("time", "time(0)", "10:00:00"), ("datetime", "datetime", "2024-02-29 10:00:00"),
            ("smalldatetime", "smalldatetime", "2024-02-29 10:00"), ("datetime2", "datetime2(3)", "2024-02-29 10:00:00.123"),
            ("datetimeoffset", "datetimeoffset(0)", "2024-02-29 10:00:00+00:00"),
        ]),
        (.sqlite, [
            ("INTEGER", nil, "7"), ("REAL", nil, "0.1"), ("NUMERIC", nil, "12.50"), ("DECIMAL(10,2)", nil, "12.5"), ("TEXT", nil, "ann"),
            ("VARCHAR(20)", nil, "007"), ("", nil, "ann"), ("DATE", nil, "2024-02-29"), ("INTEGER", nil, "ann"),
        ]),
    ]

    @Test(arguments: keys.indices)
    func aKeyOfEveryTypeIsLookedFor(index: Int) throws {
        let (driver, keys) = Self.keys[index]
        for key in keys {
            let found = try Self.condition(.equal(key.typed), key.type, exact: key.exact, driver)
            let isSent = found?.sent.contains { sent in
                switch sent {
                case .int(let whole): String(whole) == key.typed
                case .text(let text): text == key.typed
                default: false
                }
            }
            #expect(isSent == true, "\(driver) \(key.type)")
        }
    }

    /// A server would round the text to the type of the column, and the
    /// result can be the key of another row. The rows with the text in a name
    /// are searched all the same.
    @Test(arguments: [
        (.sqlserver, "decimal", "decimal(10, 2)", "1.005"), (.sqlserver, "decimal", "decimal(10, 0)", "12.5"),
        (.sqlserver, "decimal", "decimal(8, 0)", "123456789012"), (.sqlserver, "numeric", nil, "12.5"),
        (.sqlserver, "money", "money", "1.00005"), (.sqlserver, "float", "float", "0.10000000000000001"),
        (.sqlserver, "real", "real", "1.2300000001"), (.postgres, "numeric(10,2)", nil, "1.005"),
        (.postgres, "double precision", nil, "0.1000000000000000001"), (.postgres, "real", nil, "16777217"),
        (.postgres, "money", nil, "12.50"), (.mysql, "decimal(10,2)", nil, "1.005"), (.mysql, "double", nil, "9007199254740993"),
        (.sqlite, "INTEGER", nil, "9007199254740992.5"), (.libsql, "REAL", nil, "0.1000000000000000001"),
    ] as [(DriverID, String, String?, String)])
    func aNumberIsNeverRoundedToAnotherKey(driver: DriverID, type: String, exact: String?, typed: String) throws {
        let search = Self.search([column("c", type, exact: exact), column("name", "varchar(20)")])
        func statement(_ match: RowSearch.Match, in names: [String]) -> ReadingStatement? {
            search.statement(match, in: names, atMost: 20, dialect: driver.testDialect, driver: driver)
        }
        #expect(statement(.equal(typed), in: ["c"]) == nil)
        #expect(statement(.contains(typed), in: ["c", "name"]) != nil)
    }

    @Test(arguments: [
        ("1.50", "1.5", true), ("+15", "1.5e1", true), ("0.0", "-0", true), ("1200", "12e2", true), ("-1", "1", false),
        ("12", "1.2", false), ("0", "1", false), (String(repeating: "1", count: 40), String(repeating: "1", count: 39) + "2", false),
    ])
    func numbersAreComparedByAllTheirDigits(one: String, other: String, areSame: Bool) {
        #expect(NumberLimit.isSame(one, other) == areSame)
    }

    /// A cast to a length would cut the text, and what is left could be
    /// another value.
    @Test func aLongTextIsNotCut() throws {
        let long = String(repeating: "a", count: 8_001)
        #expect(try Self.condition(.equal(long), "varchar", .sqlserver)?.text == "[c] = CAST(@p1 AS varchar(max))")
        #expect(try Self.condition(.equal(String(long.dropLast())), "varchar", .sqlserver)?.text == "[c] = CAST(@p1 AS varchar(8000))")
    }

    @Test func aPartOfATextIsAParameterWithItsWildcardsEscaped() throws {
        let typed = #"50%_\o'x"#
        for (driver, text) in [
            (DriverID.postgres, #""c" ILIKE $1 ESCAPE '!'"#), (.mysql, "`c` LIKE ? ESCAPE '!'"), (.sqlite, #""c" LIKE ?1 ESCAPE '!'"#),
        ] {
            let found = try #require(try Self.condition(.contains(typed), "varchar(20)", driver))
            #expect(found.text == text)
            #expect(found.sent == [.text(#"%50!%!_\o'x%"#)])
        }
        let brackets = try #require(try Self.condition(.contains("50%"), "varchar", .sqlserver))
        #expect(brackets.text == "[c] LIKE CAST(@p1 AS varchar(7))")
        #expect(brackets.sent == [.text("%50[%]%")])
        #expect(try Self.condition(.contains("\u{1EA1}"), "varchar", .sqlserver)?.text == "[c] LIKE @p1")
    }

    /// MySQL has no name for a parameter that was sent before.
    @Test func severalColumnsShareTheText() throws {
        let columns = [column("a", "text"), column("n", "int"), column("b", "text")]
        func statement(_ match: RowSearch.Match, _ driver: DriverID) throws -> ReadingStatement {
            try #require(Self.search(columns).statement(match, in: ["a", "n", "b"], atMost: 20, dialect: driver.testDialect, driver: driver))
        }
        let postgres = try statement(.contains("x"), .postgres)
        #expect(postgres.sql == #"SELECT "id" FROM "t" WHERE "a" ILIKE $1 ESCAPE '!' OR "b" ILIKE $1 ESCAPE '!' ORDER BY "id" LIMIT 20"#)
        #expect(postgres.parameters == [.text("%x%")])
        let mysql = try statement(.contains("x"), .mysql)
        #expect(mysql.sql == "SELECT `id` FROM `t` WHERE `a` LIKE ? ESCAPE '!' OR `b` LIKE ? ESCAPE '!' ORDER BY `id` LIMIT 20")
        #expect(mysql.parameters == [.text("%x%"), .text("%x%")])
        // A letter is no value of the number.
        #expect(try statement(.equal("x"), .postgres).sql.contains(#"WHERE "a" = $1 OR "b" = $2 ORDER"#))
        #expect(try statement(.equal("1"), .postgres).parameters == [.text("1"), .int(1), .text("1")])
    }

    @Test func whatCannotBeComparedIsNotAsked() throws {
        for (match, type, driver) in [
            (.equal("ann"), "bigint", .postgres), (.equal("300"), "tinyint", .sqlserver), (.equal("ann"), "uuid", .postgres),
            (.equal("a"), "ntext", .sqlserver), (.contains("a"), "date", .postgres),
        ] as [(RowSearch.Match, String, DriverID)] {
            let found = try Self.condition(match, type, driver)
            #expect(found == nil, "\(type)")
        }
    }

    @Test func theFirstRowsNeedNoCondition() throws {
        func sql(_ driver: DriverID, _ sortedBy: [String]) -> String? {
            Self.search([], sortedBy: sortedBy).statement(.anything, in: [], atMost: 200, dialect: driver.testDialect, driver: driver)?.sql
        }
        #expect(sql(.postgres, ["id"]) == #"SELECT "id" FROM "t" ORDER BY "id" LIMIT 200"#)
        #expect(sql(.postgres, []) == #"SELECT "id" FROM "t" LIMIT 200"#)
        #expect(sql(.sqlserver, []) == "SELECT [id] FROM [t] ORDER BY (SELECT NULL) OFFSET 0 ROWS FETCH NEXT 200 ROWS ONLY")
    }

    /// Where the engine has no read-only mode a reading sends nothing else.
    @Test func everyStatementIsAProvenRead() throws {
        for driver in [DriverID.sqlserver, .libsql] {
            for match in [RowSearch.Match.equal("ann"), .equal("\u{1EA1}"), .contains("a%"), .anything] {
                let search = Self.search([column("c", "varchar")])
                let statement = try #require(search.statement(match, in: ["c"], atMost: 20, dialect: driver.testDialect, driver: driver))
                #expect(SQLReadProof.isReadOnly([SQLLexer.lex(statement.sql, driver: driver)], driver: driver), "\(statement.sql)")
            }
        }
    }

    // MARK: Lanes

    private static func side(_ held: HeldStatement? = nil) -> RecordedConnection {
        RecordedConnection(matching: .contains, replies: [.rows("SELECT", columns: ["id"], rows: [[.int(1)]])], hold: held?.hold)
    }

    /// A reading has the turn on the server for as long as it is held.
    @Test func aSearchByAnIndexWaitsForNoReading() async throws {
        let held = HeldStatement("LIKE"), reading = Self.side(held), quick = Self.side(), main = Self.side()
        let script = PlanScript(connections: [reading])
        let session = await script.session(.postgres, on: main)
        let router = PlanRouter(
            readOnly: ReadOnlyConnections(purpose: .plan, driverType: { _ in PlanScriptedDriver.self }, clock: ManualTime().clock),
            plain: PlanConnections(driverType: { _ in PlanScriptedDriver.self })
        )
        let pool = PlanConnections(purpose: .reading, driverType: { _ in PlanScriptedDriver.self })
        var search = Self.search([column("c", "text")])
        search.readingLane = .init(connections: pool, turns: ServerTurns())
        let slow = Task { [search] in
            try await search.rows(.contains("a"), in: ["c"], atMost: 20, on: session, lane: .reading, within: .seconds(600))
        }
        try await until { !reading.statements.isEmpty }

        let second = PlanScript(connections: [quick])
        let other = await second.session(.postgres, on: main)
        let found = try await within { [search] in
            try await search.rows(.equal("a"), in: ["c"], atMost: 20, on: other, lane: .interactive(through: router), within: .seconds(600))
        }
        #expect(found == [[.int(1)]])
        #expect(quick.statements.last == #"SELECT "id" FROM "t" WHERE "c" = $1 ORDER BY "id" LIMIT 20"#)
        #expect(quick.calls.last?.parameterCount == 1)

        held.release()
        let rows = try await within { try await slow.value }
        #expect(rows == [[.int(1)]])
        #expect(reading.calls.last?.parameterCount == 1)
        #expect(main.calls.isEmpty)
        await router.closeAll()
        await pool.closeAll()
    }

    /// The text cannot be in the column `code`, whose character set lacks one
    /// of its letters, and can be in the column `name`.
    @Test(arguments: [(3988, true), (1267, true), (1270, true), (3854, true), (1064, false)] as [(Int32, Bool)])
    func aColumnThatCannotHoldTheTextHasNoMatch(code: Int32, isNoMatch: Bool) async throws {
        let refusal = DriverError.queryFailed(message: "refused", code: code)
        let side = RecordedConnection(matching: .contains, replies: [
            .fails("'!' OR ", with: refusal), .fails("WHERE `code`", with: refusal),
            .rows("WHERE `name` LIKE", columns: ["id"], rows: [[.int(1)]]),
        ])
        let session = await PlanScript(connections: [side]).session(.mysql, on: Self.side())
        let pool = PlanConnections(purpose: .reading, driverType: { _ in PlanScriptedDriver.self })
        var search = Self.search([column("code", "varchar(20)"), column("name", "varchar(20)")])
        search.readingLane = .init(connections: pool, turns: ServerTurns())
        func rows(_ match: RowSearch.Match, _ names: [String]) async throws -> [[BerryValue]]? {
            try await search.rows(match, in: names, atMost: 20, on: session, lane: .reading, within: .seconds(600))
        }
        if isNoMatch {
            let both = try await rows(.contains("\u{1EBF}"), ["code", "name"])
            #expect(both == [[.int(1)]])
            let one = try await rows(.equal("\u{1EBF}"), ["code"])
            #expect(one == [])
        } else {
            await #expect(throws: DriverError.self) { try await rows(.equal("a"), ["code"]) }
        }
        await pool.closeAll()
    }

    /// The connection says so by itself: no statement with parameters is
    /// tried before.
    @Test func aConnectionWithoutParametersIsSentLiterals() async throws {
        let side = Self.side()
        await side.reportValueForm(.literals)
        let session = await PlanScript(connections: [side]).session(.mysql, on: Self.side())
        let pool = PlanConnections(purpose: .reading, driverType: { _ in PlanScriptedDriver.self })
        var search = Self.search([column("id", "int"), column("c", "varchar(20)")])
        search.readingLane = .init(connections: pool, turns: ServerTurns())
        func rows(_ match: RowSearch.Match, _ names: [String]) async throws -> [[BerryValue]]? {
            try await search.rows(match, in: names, atMost: 20, on: session, lane: .reading, within: .seconds(600))
        }
        for (match, names) in [(.equal("7"), ["id"]), (.equal("a'b"), ["c"]), (.contains("50%"), ["c"])] as [(RowSearch.Match, [String])] {
            let found = try await rows(match, names)
            #expect(found == [[.int(1)]])
        }
        let sent = side.calls.filter { $0.sql?.hasPrefix("SELECT `id`") == true }
        #expect(sent.compactMap(\.sql) == [
            "SELECT `id` FROM `t` WHERE `id` = 7 ORDER BY `id` LIMIT 20",
            "SELECT `id` FROM `t` WHERE `c` = 'a''b' ORDER BY `id` LIMIT 20",
            "SELECT `id` FROM `t` WHERE `c` LIKE '%50!%%' ESCAPE '!' ORDER BY `id` LIMIT 20",
        ])
        #expect(sent.allSatisfy { $0.parameterCount == 0 })

        await side.reportValueForm(.neither(characterSet: "gbk"))
        await #expect(throws: ValuesNotSendable(characterSet: "gbk")) { try await rows(.equal("\u{E9}"), ["c"]) }
        #expect(side.calls.filter { $0.sql?.hasPrefix("SELECT `id`") == true }.count == 3)
        await pool.closeAll()
    }

    @Test func nothingIsSentWhenNothingCanBeCompared() async throws {
        let script = PlanScript(connections: [])
        let session = await script.session(.postgres, on: Self.side())
        let found = try await Self.search([column("c", "bigint")]).rows(
            .equal("ann"), in: ["c"], atMost: 20, on: session, lane: .reading, within: .seconds(600)
        )
        #expect(found == nil)
        #expect(script.configs.isEmpty)
    }
}

/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("Search of rows on a server", .serialized, .timeLimit(.minutes(10)))
struct RowSearchServerTests {
    typealias Engine = StatementParameterServerTests.Engine

    private func newTable(_ config: ConnectionConfig) -> TableRef {
        DriverRegistry.register(PostgresDriver.self)
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        DriverRegistry.register(LibSQLDriver.self)
        DriverRegistry.register(SQLiteDriver.self)
        let schema: String? = switch config.driver {
        case .postgres: "public"
        case .sqlserver: "dbo"
        case .mysql: config.database
        default: nil
        }
        return TableRef(database: schema, name: AlterationFixture.uniqueName("berry_search"))
    }

    /// 20,000 rows with an index on each column. `label` has blanks at the end.
    private func onTable(_ config: ConnectionConfig, _ body: (AlterationFixture, RowSearch) async throws -> Void) async throws {
        let table = newTable(config)
        let name = config.driver.testDialect.qualifiedName(of: table)
        var setup = [
            "CREATE TABLE \(name) (id INT NOT NULL PRIMARY KEY, code VARCHAR(20) NOT NULL, label CHAR(10) NOT NULL, amount DECIMAL(10,2) NOT NULL)",
        ]
        for start in stride(from: 0, to: 20_000, by: 1_000) {
            let rows = (start..<start + 1_000).map { "(\($0), 'K\($0)', 'L\($0)', \($0).25)" }
            setup.append("INSERT INTO \(name) (id, code, label, amount) VALUES " + rows.joined(separator: ", "))
        }
        for column in ["code", "label", "amount"] { setup.append("CREATE INDEX \(table.name)_\(column) ON \(name) (\(column))") }
        switch config.driver {
        case .postgres: setup.append("ANALYZE \(name)")
        case .mysql: setup.append("ANALYZE TABLE \(name)")
        case .sqlserver: setup.append("UPDATE STATISTICS \(name)")
        default: break
        }
        try await AlterationFixture.run(config, setup: setup, cleanup: ["DROP TABLE IF EXISTS \(name)"]) { fixture in
            let columns = try await fixture.detail(table).columns
            try await body(fixture, RowSearch(table, columns: columns, showing: ["id"], sortedBy: ["id"]))
        }
    }

    private static let values = [("id", "1234"), ("code", "K1234"), ("label", "L1234"), ("amount", "1234.25")]

    private func expectRowsAreFound(_ config: ConnectionConfig) async throws {
        try await onTable(config) { fixture, search in
            let router = PlanRouter()
            var failure: (any Error)?
            do {
                for (column, text) in Self.values {
                    let found = try await search.rows(
                        .equal(text), in: [column], atMost: 20, on: fixture.session, lane: .interactive(through: router), within: .seconds(60)
                    )
                    #expect(found == [[.int(1234)]], "\(column)")
                }
                let part = try await search.rows(
                    .contains("k299"), in: ["code"], atMost: 20, on: fixture.session, lane: .reading, within: .seconds(60)
                )
                let named: [[BerryValue]] = [[.int(299)]] + (2_990..<3_000).map { (id: Int64) in [.int(id)] }
                #expect(part == named)
                let first = try await search.rows(.anything, in: [], atMost: 2, on: fixture.session, lane: .reading, within: .seconds(60))
                #expect(first == [[.int(0)], [.int(1)]])
            } catch { failure = error }
            await router.closeAll()
            if let failure { throw failure }
        }
    }

    @Test(arguments: Engine.available)
    func aRowIsFoundByEachOfItsValues(engine: Engine) async throws {
        try await expectRowsAreFound(try #require(engine.config))
    }

    @Test func aRowOfASQLiteFileIsFoundByEachOfItsValues() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-search-\(UUID().uuidString).sqlite")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        try await expectRowsAreFound(.sqlite(path: file.path))
    }

    /// The types a key can have, a value as the server is given it, and the
    /// text by which its row is found.
    private static func keys(_ engine: Engine) -> [(type: String, stored: String, typed: String)] {
        switch engine {
        case .postgres:
            [
                ("smallint", "7", "7"), ("integer", "-7", "-7"), ("bigint", "9223372036854775807", "9223372036854775807"),
                ("numeric", "0.1234567890123456789", "0.1234567890123456789"), ("numeric(10,2)", "12.5", "12.5"),
                ("double precision", "0.1", "0.1"), ("real", "1.23", "1.23"), ("text", "'ann'", "ann"), ("varchar(20)", "'a''n'", "a'n"),
                ("char(5)", "'ann'", "ann"), ("uuid", "'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'", "A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11"),
                ("boolean", "true", "yes"), ("date", "'2024-02-29'", "2024-02-29"), ("time", "'10:00:01'", "10:00:01"),
                ("timestamp", "'2024-02-29 10:00:00.5'", "2024-02-29 10:00:00.5"),
                ("timestamptz", "'2024-02-29 10:00:00+00'", "2024-02-29 17:00:00+07"),
            ]
        case .mysql, .mariadb:
            [
                ("tinyint", "7", "7"), ("mediumint", "7", "7"), ("int", "-7", "-7"),
                ("bigint unsigned", "18446744073709551615", "18446744073709551615"),
                ("decimal(30,10)", "12345678901234567890.0123456789", "12345678901234567890.0123456789"),
                ("double", "0.1", "0.1"), ("float", "0.5", "0.5"), ("char(5)", "'ann'", "ann"), ("varchar(20)", "'a''n'", "a'n"),
                ("varchar(20) character set latin1", "'\u{E9}t\u{E9}'", "\u{E9}t\u{E9}"), ("enum('a','b')", "'b'", "b"), ("year", "2024", "2024"),
                ("date", "'2024-02-29'", "2024-02-29"), ("time", "'10:00:01'", "10:00:01"),
                ("datetime", "'2024-02-29 10:00:00'", "2024-02-29 10:00:00"), ("timestamp null", "'2024-02-29 10:00:00'", "2024-02-29 10:00:00"),
            ]
        case .sqlserver:
            [
                ("tinyint", "7", "7"), ("smallint", "7", "7"), ("int", "-7", "-7"), ("bigint", "9223372036854775807", "9223372036854775807"),
                ("decimal(10,2)", "12.5", "12.5"), ("numeric(38,0)", String(repeating: "9", count: 38), String(repeating: "9", count: 38)),
                ("money", "12.5", "12.5"), ("smallmoney", "12.5", "1.25e1"), ("float", "0.1", "0.1"), ("real", "0.5", "0.5"),
                ("char(5)", "'ann'", "ann"), ("varchar(20)", "'a''n'", "a'n"), ("nchar(5)", "N'\u{1EA1}n'", "\u{1EA1}n"),
                ("nvarchar(20)", "N'\u{1EA1}n'", "\u{1EA1}n"), ("bit", "1", "true"),
                ("uniqueidentifier", "'A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11'", "a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"),
                ("date", "'20240229'", "2024-02-29"), ("time(0)", "'10:00:01'", "10:00:01"),
                ("datetime", "'2024-02-29T10:00:00'", "2024-02-29T10:00:00"), ("smalldatetime", "'2024-02-29T10:00:00'", "2024-02-29T10:00:00"),
                ("datetime2(3)", "'2024-02-29T10:00:00.123'", "2024-02-29 10:00:00.123"),
                ("datetimeoffset(0)", "'2024-02-29T10:00:00+00:00'", "2024-02-29 10:00:00+00:00"),
            ]
        case .libsql:
            [("INTEGER", "7", "7"), ("REAL", "0.1", "0.1"), ("NUMERIC", "12.5", "12.50"), ("TEXT", "'007'", "007"), ("DATE", "'2024-02-29'", "2024-02-29")]
        }
    }

    /// Beside the row that is looked for there is one without values.
    @Test(arguments: Engine.available)
    func aKeyOfEveryTypeFindsItsRow(engine: Engine) async throws {
        let config = try #require(engine.config), keys = Self.keys(engine), table = newTable(config)
        let name = config.driver.testDialect.qualifiedName(of: table)
        let columns = keys.indices.map { "k\($0)" }
        let types = zip(columns, keys).map { "\($0) \($1.type)" + (config.driver == .sqlserver ? " NULL" : "") }
        let setup = [
            "CREATE TABLE \(name) (id INT NOT NULL PRIMARY KEY, \(types.joined(separator: ", ")))",
            "INSERT INTO \(name) (id, \(columns.joined(separator: ", "))) VALUES (1, \(keys.map(\.stored).joined(separator: ", ")))",
            "INSERT INTO \(name) (id) VALUES (2)",
        ]
        try await AlterationFixture.run(config, setup: setup, cleanup: ["DROP TABLE IF EXISTS \(name)"]) { fixture in
            let search = RowSearch(table, columns: try await fixture.detail(table).columns, showing: ["id"], sortedBy: ["id"])
            let router = PlanRouter()
            for (column, key) in zip(columns, keys) {
                do {
                    let found = try await search.rows(
                        .equal(key.typed), in: [column], atMost: 20, on: fixture.session, lane: .interactive(through: router), within: .seconds(60)
                    )
                    #expect(found == [[.int(1)]], "\(key.type)")
                } catch { Issue.record(error, "\(key.type)") }
            }
            await router.closeAll()
        }
    }

    /// `\u{1EBF}` is no letter of latin1, and `?` is what a server that
    /// converted it all the same would look for.
    @Test(arguments: Engine.available.filter { $0.driver == .mysql })
    func aTextOutsideTheCharacterSetHasNoMatch(engine: Engine) async throws {
        let config = try #require(engine.config), table = newTable(config)
        let name = config.driver.testDialect.qualifiedName(of: table)
        let setup = [
            "CREATE TABLE \(name) (id INT PRIMARY KEY, code VARCHAR(20) CHARACTER SET latin1, name VARCHAR(20) CHARACTER SET utf8mb4)",
            "INSERT INTO \(name) VALUES (1, '?', 'a'), (2, 'b', '\u{1EBF}')",
        ]
        try await AlterationFixture.run(config, setup: setup, cleanup: ["DROP TABLE IF EXISTS \(name)"]) { fixture in
            let search = RowSearch(table, columns: try await fixture.detail(table).columns, showing: ["id"], sortedBy: ["id"])
            let router = PlanRouter()
            for (match, columns, expected) in [
                (.equal("\u{1EBF}"), ["code"], []), (.contains("\u{1EBF}"), ["code"], []), (.contains("\u{1EBF}"), ["code", "name"], [[.int(2)]]),
            ] as [(RowSearch.Match, [String], [[BerryValue]])] {
                do {
                    let found = try await search.rows(
                        match, in: columns, atMost: 20, on: fixture.session, lane: .interactive(through: router), within: .seconds(60)
                    )
                    #expect(found == expected, "\(match) \(columns)")
                } catch { Issue.record(error, "\(match) \(columns)") }
            }
            await router.closeAll()
        }
    }

    /// The settings of a second connection that make it take no parameters, and
    /// whether the server still reads its text as UTF-8. MySQL has neither of
    /// the two modes.
    private static let sessionsWithoutParameters: [(Engine, String, Bool)] = {
        var all: [(Engine, String, Bool)] = ["ORACLE", "MSSQL"].map { (Engine.mariadb, "SET SESSION sql_mode = '\($0)'", true) }
        for engine in [Engine.mysql, .mariadb] {
            for characterSet in ["gbk", "big5", "sjis", "cp932", "ujis", "euckr", "cp1251"] {
                all.append((engine, "SET SESSION character_set_client = '\(characterSet)'", false))
            }
        }
        return all.filter { $0.0.config != nil }
    }()

    @Test(arguments: sessionsWithoutParameters)
    func aKeyIsFoundWhereNoParametersAreTaken(engine: Engine, setting: String, isUTF8: Bool) async throws {
        let config = try #require(engine.config), table = newTable(config)
        let name = config.driver.testDialect.qualifiedName(of: table)
        let setup = [
            "CREATE TABLE \(name) (id INT PRIMARY KEY, price DECIMAL(10,2), code VARCHAR(20) CHARACTER SET utf8mb4)",
            "INSERT INTO \(name) VALUES (1, 12.5, 'a''n'), (2, 7, '\u{E9}t\u{E9}'), (3, 8, '50%'), (4, 9, _utf8mb4 X'615C62')",
        ]
        try await AlterationFixture.run(config, setup: setup, cleanup: ["DROP TABLE IF EXISTS \(name)"]) { fixture in
            let connection = try await MySQLDriver().connect(config)
            for try await _ in connection.execute(setting) {}
            let session = await PlanScript(connections: [connection]).session(.mysql, on: RecordedConnection(replies: []))
            let pool = PlanConnections(purpose: .reading, driverType: { _ in PlanScriptedDriver.self })
            var search = RowSearch(table, columns: try await fixture.detail(table).columns, showing: ["id"], sortedBy: ["id"])
            search.readingLane = .init(connections: pool, turns: ServerTurns())
            for (match, column, id) in [
                (.equal("1"), "id", 1), (.equal("12.50"), "price", 1), (.equal("a'n"), "code", 1), (.contains("'"), "code", 1),
                (.contains("0%"), "code", 3), (.equal(#"a\b"#), "code", 4), (.equal("\u{E9}t\u{E9}"), "code", 2),
            ] as [(RowSearch.Match, String, Int64)] {
                do {
                    let found = try await search.rows(match, in: [column], atMost: 20, on: session, lane: .reading, within: .seconds(60))
                    #expect(found == [[.int(id)]], "\(match)")
                    #expect(isUTF8 || id != 2, "\(match)")
                } catch is ValuesNotSendable where !isUTF8 && id == 2 {
                } catch { Issue.record(error, "\(match)") }
            }
            await pool.closeAll()
        }
    }

    private func rows(_ statement: ReadingStatement, prefix: String = "", on fixture: AlterationFixture) async throws -> [[BerryValue]] {
        let connection = try #require(fixture.session.connection as? any ParameterBinding)
        var rows: [[BerryValue]] = []
        for try await event in connection.execute(prefix + statement.sql, binding: statement.binding, in: nil) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    private func number(_ rows: [[BerryValue]], column: Int = 0) throws -> Int {
        try rows.reduce(0) { sum, row in
            let text = try #require(row[column].displayString)
            return sum + (try #require(Int(text)))
        }
    }

    /// Of a parameter that had another type than the column the server would
    /// read all 20,000 entries of the index.
    @Test(arguments: Engine.available.filter { $0.driver != .libsql })
    func theIndexAnswers(engine: Engine) async throws {
        try await onTable(try #require(engine.config)) { fixture, search in
            for (column, text) in Self.values {
                let statement = try #require(search.statement(
                    .equal(text), in: [column], atMost: 20, dialect: fixture.session.dialect, driver: engine.driver
                ))
                switch engine.driver {
                case .postgres:
                    let plan = try await rows(statement, prefix: "EXPLAIN ", on: fixture).compactMap { $0.first?.displayString }.joined(separator: "\n")
                    #expect(plan.contains("Index Cond: ") && !plan.contains("Seq Scan"), "\(plan)")
                case .mysql:
                    let status = "SHOW SESSION STATUS WHERE Variable_name IN ('Handler_read_next', 'Handler_read_rnd_next')"
                    let before = try number(try await fixture.rows(status), column: 1)
                    _ = try await rows(statement, on: fixture)
                    let read = try number(try await fixture.rows(status), column: 1) - before
                    // `SHOW` counts the lines of its own answer.
                    #expect(read < 5_000, "\(column): \(read) entries")
                default:
                    let pages = "SELECT logical_reads FROM sys.dm_exec_sessions WHERE session_id = @@SPID"
                    // The first run also reads the catalog, to compile it.
                    _ = try await rows(statement, on: fixture)
                    _ = try await fixture.rows(pages)
                    let start = try number(try await fixture.rows(pages))
                    let before = try number(try await fixture.rows(pages))
                    _ = try await rows(statement, on: fixture)
                    let read = try number(try await fixture.rows(pages)) - before - (before - start)
                    #expect(read <= 15, "\(column): \(read) pages")
                }
            }
        }
    }
}
