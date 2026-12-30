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

/// The numbers of some statements, added up.
private struct Numbers: Equatable {
    var rows = 0
    var filled = 0
    var longest = 0
    var withoutParent = 0
    var values: [String: Int] = [:]
}

/// A table of 10,000 rows with the key (`shop`, `code`), 1,000 rows for each
/// shop, and its parent table of 20,000.
struct ReadingScene {
    static let measures: [ReadingMeasure] = [.rows, .filled("note"), .longest("note"), .values("note", atMost: 20)]
    static let rowsOfShop = 1000

    let fixture: AlterationFixture
    let table: TableRef
    let parent: TableRef
    let detail: TableDetail

    var driver: DriverID { fixture.session.config.driver }

    static func run(_ config: ConnectionConfig, _ body: (ReadingScene) async throws -> Void) async throws {
        let schema: String? = switch config.driver {
        case .postgres: "public"
        case .sqlserver: "dbo"
        case .mysql: config.database
        default: nil
        }
        let name = AlterationFixture.uniqueName("berry_read")
        let table = TableRef(database: schema, name: name), parent = TableRef(database: schema, name: name + "_p")
        let dialect = config.driver.testDialect
        let tableName = dialect.qualifiedName(of: table), parentName = dialect.qualifiedName(of: parent)
        var setup = [
            "CREATE TABLE \(parentName) (id INT NOT NULL PRIMARY KEY)",
            "CREATE TABLE \(tableName) (shop INT NOT NULL, code VARCHAR(20) NOT NULL, note VARCHAR(20), product INT, PRIMARY KEY (shop, code))",
        ]
        // SQL Server takes 1,000 rows in one INSERT.
        for start in stride(from: 0, to: 20_000, by: 1000) {
            setup.append("INSERT INTO \(parentName) (id) VALUES " + (start..<start + 1000).map { "(\($0))" }.joined(separator: ", "))
        }
        for shop in 0..<10 {
            let rows = (0..<rowsOfShop).map { "(\(shop), '\(code($0))', \(note($0).map { "'\($0)'" } ?? "NULL"), \($0 % 5 == 0 ? "NULL" : "\($0 * 25)"))" }
            setup.append("INSERT INTO \(tableName) (shop, code, note, product) VALUES " + rows.joined(separator: ", "))
        }
        switch config.driver {
        case .postgres: setup += ["ANALYZE \(tableName)", "ANALYZE \(parentName)"]
        case .mysql: setup += ["ANALYZE TABLE \(tableName), \(parentName)"]
        case .sqlserver: setup += ["UPDATE STATISTICS \(tableName)", "UPDATE STATISTICS \(parentName)"]
        default: break
        }
        try await AlterationFixture.run(
            config, setup: setup, cleanup: ["DROP TABLE IF EXISTS \(tableName)", "DROP TABLE IF EXISTS \(parentName)"]
        ) { fixture in
            try await body(ReadingScene(fixture: fixture, table: table, parent: parent, detail: try await Self.detail(table, fixture)))
        }
    }

    /// With the unique keys, which `tableDetail(_:)` leaves out.
    static func detail(_ table: TableRef, _ fixture: AlterationFixture) async throws -> TableDetail {
        let details = try await fixture.session.connection.introspector.tableDetails([table])
        return try #require(details.first)
    }

    /// With gaps, and in an order that depends on the collation.
    private static func code(_ index: Int) -> String { ["K", "k-", "", "B "][index % 4] + "\(index * 7)" }

    private static func note(_ index: Int) -> String? { index % 9 == 0 ? nil : "note \(index % 12)" }

    /// Three rows of ten shops are looked for in a parent that ends at 19,999.
    var allMeasures: [ReadingMeasure] {
        Self.measures + [.withoutParent(ParentKey(columns: ["product"], parent: parent, key: ["id"]))]
    }

    func statements(_ measures: [ReadingMeasure], rowID: String? = nil) throws -> ReadingStatements {
        // Only SQLite and libSQL look at it.
        let definition = SQLiteTableText("CREATE TABLE t (shop INT, code VARCHAR(20), PRIMARY KEY (shop, code))")
        let key = try #require(ReadingKey(of: detail, driver: driver, rowID: rowID, definition: definition))
        #expect(key == rowID.map { .rowID($0) } ?? .columns(["shop", "code"]))
        return try ReadingStatements(
            TableReading(table: table, measures: measures), columns: detail.columns, key: key, dialect: fixture.session.dialect, driver: driver
        )
    }

    /// Sends the values as a reading does, apart from the text.
    func rows(_ statement: ReadingStatement, prefix: String = "") async throws -> [[BerryValue]] {
        let connection = try #require(fixture.session.connection as? any ParameterBinding)
        var rows: [[BerryValue]] = []
        for try await event in connection.execute(prefix + statement.sql, binding: statement.binding, in: nil) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    /// Adds the answers to `numbers`, and gives back what follows them in the
    /// answer.
    fileprivate func add(_ statements: [ReadingStatement], to numbers: inout Numbers) async throws -> [BerryValue] {
        var key: [BerryValue] = []
        for statement in statements {
            let answer = try await rows(statement)
            switch statement.answer {
            case .totals(let measures, let endsWithKey):
                let row = try #require(answer.first)
                numbers.rows += try Self.number(row[0])
                for (measure, value) in zip(measures, row.dropFirst()) where !value.isNull {
                    let number = try Self.number(value)
                    switch measure {
                    case .filled: numbers.filled += number
                    case .longest: numbers.longest = max(numbers.longest, number)
                    case .withoutParent: numbers.withoutParent += number
                    case .rows, .values: break
                    }
                }
                if endsWithKey { key = Array(row.dropFirst(1 + measures.count)) }
            case .values:
                for row in answer { numbers.values[row[0].displayString ?? "", default: 0] += try Self.number(row[1]) }
            case .end, .span, .rows:
                break
            }
        }
        return key
    }

    static func number(_ value: BerryValue) throws -> Int {
        let text = try #require(value.displayString)
        return try #require(Int(text))
    }

    /// The first number of an answer.
    static func number(in answer: [[BerryValue]]) throws -> Int {
        let value = try #require(answer.first?.first)
        return try number(value)
    }

    /// Reads the table in parts of `size` rows.
    fileprivate func parts(_ statements: ReadingStatements, size: Int) async throws -> Numbers {
        var numbers = Numbers()
        var mark: ReadingMark?
        repeat {
            let before = mark
            switch statements.end(ofPart: size, after: mark) {
            case .known(let end):
                _ = try await add(statements.part(size: size, after: mark, upTo: end), to: &numbers)
                mark = end
            case .ask(let ask):
                let end = try statements.mark(from: try await rows(ask).first ?? [])
                _ = try await add(statements.part(size: size, after: mark, upTo: end), to: &numbers)
                mark = end
            case .inPart:
                let key = try await add(statements.part(size: size, after: mark, upTo: nil), to: &numbers)
                mark = try statements.mark(from: key)
            }
            // The rows up to it can count as none, and the loop would not end.
            if let mark, mark == before { throw ConformanceFailure("a part of \(size) rows ends where it began") }
        } while mark != nil && numbers.rows <= 10 * Self.rowsOfShop
        return numbers
    }

    /// Reads the table in one go and in parts of two sizes.
    func expectPartsAddUp(_ statements: ReadingStatements) async throws {
        var whole = Numbers()
        _ = try await add(statements.whole(of: 10_000), to: &whole)
        #expect(whole.rows == 10_000 && whole.longest == 7 && whole.values.count == 12)
        #expect(whole.filled == whole.values.values.reduce(0, +))
        // The products from 20,000 on, without the fifth that is NULL.
        #expect(whole.withoutParent == 1600)
        for size in [97, 1000] {
            let parts = try await self.parts(statements, size: size)
            #expect(parts == whole, "\(driver), \(size) rows")
        }
    }

    /// A mark in the middle of the table, from a part that ends there.
    func middle(_ statements: ReadingStatements) async throws -> ReadingMark? {
        let size = 5 * Self.rowsOfShop + 500
        if case .ask(let ask) = statements.end(ofPart: size, after: nil) {
            return try statements.mark(from: try await rows(ask).first ?? [])
        }
        var numbers = Numbers()
        return try statements.mark(from: try await add(statements.part(size: size, after: nil, upTo: nil), to: &numbers))
    }
}

/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("Reading a table on a server", .serialized, .timeLimit(.minutes(10)))
struct ReadingStatementServerTests {
    typealias Engine = StatementParameterServerTests.Engine

    private func onTable(_ engine: Engine, _ body: (ReadingScene) async throws -> Void) async throws {
        DriverRegistry.register(PostgresDriver.self)
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        DriverRegistry.register(LibSQLDriver.self)
        try await ReadingScene.run(try #require(engine.config), body)
    }

    @Test(arguments: Engine.available)
    func partsAddUpToTheTable(engine: Engine) async throws {
        try await onTable(engine) { scene in
            try await scene.expectPartsAddUp(try scene.statements(scene.allMeasures))
        }
    }

    /// By the key and by the number of the row, and neither reads the rows
    /// before a mark.
    @Test func partsOfASQLiteFileAddUp() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-read-\(UUID().uuidString).sqlite")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        try await ReadingScene.run(.sqlite(path: file.path)) { scene in
            for rowID in [nil, "rowid"] {
                let statements = try scene.statements(scene.allMeasures, rowID: rowID)
                try await scene.expectPartsAddUp(statements)
                let mark = try #require(try await scene.middle(statements))
                guard case .ask(let ask) = statements.end(ofPart: 100, after: mark) else { throw ConformanceFailure("no end to ask for") }
                let end = try statements.mark(from: try await scene.rows(ask).first ?? [])
                for statement in [ask] + statements.part(size: 100, after: mark, upTo: end) {
                    let plan = try await scene.rows(statement, prefix: "EXPLAIN QUERY PLAN ").compactMap { $0.last?.displayString }
                    let seek = rowID == nil ? "((shop,code)>(?,?)" : "(rowid>?"
                    #expect(plan.filter { $0.hasPrefix("SEARCH c ") && $0.contains(seek) }.count == 1, "\(plan)")
                    #expect(plan.filter { $0.hasPrefix("SCAN c") || $0.hasPrefix("SCAN p") }.isEmpty, "\(plan)")
                }
            }
        }
    }

    /// A column of any type can hold a BLOB, and it stands behind the others.
    @Test func aBlobInAKeyOfSQLiteIsFoundBeforehand() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-read-\(UUID().uuidString).sqlite")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        let create = "CREATE TABLE t (k NUMERIC NOT NULL PRIMARY KEY) WITHOUT ROWID"
        try await AlterationFixture.run(.sqlite(path: file.path), setup: [
            create, "INSERT INTO t (k) VALUES (1), ('a'), (x'00')",
        ], cleanup: []) { fixture in
            let table = TableRef(name: "t")
            let detail = try await ReadingScene.detail(table, fixture)
            let key = try #require(ReadingKey(of: detail, driver: .sqlite, definition: SQLiteTableText(create)))
            let statements = try ReadingStatements(
                TableReading(table: table, measures: [.rows]), columns: detail.columns, key: key,
                dialect: fixture.session.dialect, driver: .sqlite
            )
            let ask = try #require(statements.typeOfLargestKey())
            let withBlob = try await fixture.rows(ask)
            #expect(withBlob == [[.text("blob")]])
            try await fixture.rows("DELETE FROM t WHERE k = x'00'")
            let without = try await fixture.rows(ask)
            #expect(without == [[.text("text")]])
        }
    }

    /// The rows of a sample are different ones, and no more than were asked for.
    @Test(arguments: Engine.available)
    func aSampleIsAPartOfTheTable(engine: Engine) async throws {
        try await onTable(engine) { scene in
            let sample = try scene.statements(scene.allMeasures).sample(rows: 2000, of: 10_000)
            var numbers = Numbers()
            _ = try await scene.add(sample.statements, to: &numbers)
            #expect(numbers.rows <= 2000)
            // Whole pages: how many are picked is up to the server.
            if sample.kind == .firstAndLast { #expect(numbers.rows == 2000) }
        }
    }

    /// The statistics say 100,000 rows and there are 10,000.
    @Test(arguments: Engine.available.filter { $0.driver == .mysql })
    func aSampleOfASmallerTableReadsNoRowTwice(engine: Engine) async throws {
        try await onTable(engine) { scene in
            let sample = try scene.statements(scene.allMeasures).sample(rows: 16_000, of: 100_000)
            #expect(sample.kind == .firstAndLast)
            var numbers = Numbers()
            _ = try await scene.add(sample.statements, to: &numbers)
            #expect(numbers.rows == 10_000 && numbers.withoutParent == 1600)
        }
    }

    /// The last value of each is one that the driver has no number or no
    /// moment for. Some dates have a month or day 0, which a server refuses
    /// in the text of a statement and takes as a parameter.
    private static let mySQLKeys: [(type: String, values: [String])] = [
        ("BIGINT UNSIGNED", ["1", "9007199254740993", "9223372036854775807", "9223372036854775808", "18446744073709551614", "18446744073709551615"]),
        ("DATETIME(6)", [
            "0000-00-00 00:00:00", "2020-00-00 00:00:00", "2020-01-00 00:00:00", "1000-01-01 00:00:00", "1835-01-01 00:00:00", "2024-02-29 12:30:00.000001", "2024-02-29 12:30:00.000002", "2106-01-01 00:00:00",
            "9999-12-31 00:00:00",
        ]),
        ("DATE", ["0000-00-00", "2020-00-00", "2020-01-00", "1000-01-01", "1969-12-31", "2024-02-28", "2024-02-29", "2106-01-01", "9999-12-31"]),
    ]

    @Test(arguments: Engine.available.filter { $0.driver == .mysql }, mySQLKeys.indices)
    func everyValueOfAMySQLKeyFindsItsPlace(engine: Engine, index: Int) async throws {
        let column = Self.mySQLKeys[index]
        DriverRegistry.register(MySQLDriver.self)
        let config = try #require(engine.config)
        let name = AlterationFixture.uniqueName("berry_read")
        try await AlterationFixture.run(config, setup: [
            "SET SESSION sql_mode = ''",
            "CREATE TABLE \(name) (k \(column.type) NOT NULL PRIMARY KEY)",
            "INSERT INTO \(name) (k) VALUES " + column.values.map { "('\($0)')" }.joined(separator: ", "),
            "SET SESSION sql_mode = 'STRICT_TRANS_TABLES,NO_ZERO_DATE,NO_ZERO_IN_DATE'",
        ], cleanup: ["DROP TABLE IF EXISTS \(name)"]) { fixture in
            let table = TableRef(database: config.database, name: name)
            let detail = try await ReadingScene.detail(table, fixture)
            let scene = ReadingScene(fixture: fixture, table: table, parent: table, detail: detail)
            let key = try #require(ReadingKey(of: detail, driver: .mysql))
            let statements = try ReadingStatements(
                TableReading(table: table, measures: [.rows]), columns: detail.columns, key: key,
                dialect: fixture.session.dialect, driver: .mysql
            )
            for size in [1, 2] {
                let read = try await scene.parts(statements, size: size)
                #expect(read.rows == column.values.count, "\(column.type), \(size) rows")
            }
        }
    }

    /// 100 rows in the middle of the table and of a shop, on MySQL and
    /// MariaDB by the entries of the index that the server counts.
    @Test(arguments: Engine.available.filter { $0.driver == .mysql })
    func keysOfTwoColumnsSeekOnMySQL(engine: Engine) async throws {
        try await onTable(engine) { scene in
            let statements = try scene.statements([.filled("note")])
            let mark = try #require(try await scene.middle(statements))
            guard case .ask(let ask) = statements.end(ofPart: 100, after: mark) else { throw ConformanceFailure("no end to ask for") }
            func entries() async throws -> Int {
                let rows = try await scene.fixture.rows("SHOW SESSION STATUS WHERE Variable_name IN ('Handler_read_key', 'Handler_read_next')")
                return try rows.reduce(0) { try $0 + ReadingScene.number($1[1]) }
            }
            let start = try await entries()
            let end = try statements.mark(from: try await scene.rows(ask).first ?? [])
            let asked = try await entries()
            let part = try #require(statements.part(size: 100, after: mark, upTo: end).first)
            let answer = try await scene.rows(part)
            let read = try await entries()
            #expect(try ReadingScene.number(in: answer) == 100)
            #expect(asked - start <= 200 && read - asked <= 200, "\(asked - start), \(read - asked)")
        }
    }

    /// The whole table has more than 50 pages.
    @Test(.enabled(if: TestServer.sqlServer != nil))
    func keysOfTwoColumnsSeekOnSQLServer() async throws {
        try await onTable(.sqlserver) { scene in
            let statements = try scene.statements([.filled("note")])
            let mark = try #require(try await scene.middle(statements))
            let part = try #require(statements.part(size: 100, after: mark, upTo: nil).first)
            func pages() async throws -> Int {
                let rows = try await scene.fixture.rows("SELECT logical_reads FROM sys.dm_exec_sessions WHERE session_id = @@SPID")
                return try ReadingScene.number(in: rows)
            }
            // The first run also reads the catalog, to compile the statement.
            _ = try await scene.rows(part)
            _ = try await pages()
            let start = try await pages()
            let between = try await pages()
            let answer = try await scene.rows(part)
            let read = try await pages() - between - (between - start)
            #expect(try ReadingScene.number(in: answer) == 100)
            #expect(read <= 15, "\(read) pages")
        }
    }

    /// The plans of a part of `size` rows in the middle, after that of its end.
    private func plans(_ scene: ReadingScene, _ measures: [ReadingMeasure], size: Int) async throws -> [String] {
        let statements = try scene.statements(measures)
        let mark = try #require(try await scene.middle(statements))
        guard case .ask(let ask) = statements.end(ofPart: size, after: mark) else { throw ConformanceFailure("no end to ask for") }
        let end = try statements.mark(from: try await scene.rows(ask).first ?? [])
        var plans: [String] = []
        for statement in [ask] + statements.part(size: size, after: mark, upTo: end) {
            let lines = try await scene.rows(statement, prefix: "EXPLAIN (ANALYZE, TIMING OFF) ")
            plans.append(lines.compactMap { $0.first?.displayString }.joined(separator: "\n"))
        }
        return plans
    }

    @Test(.enabled(if: TestServer.postgres != nil))
    func keysOfTwoColumnsSeekOnPostgres() async throws {
        try await onTable(.postgres) { scene in
            let plans = try await self.plans(scene, ReadingScene.measures, size: 100)
            #expect(plans.count == 3)
            for plan in plans {
                #expect(plan.contains("Index Cond: (ROW(shop, ") || plan.contains("Index Cond: ((ROW(shop, "), "\(plan)")
                #expect(!plan.contains("Seq Scan"), "\(plan)")
            }
        }
    }

    /// Each row looks its parent up by the key.
    @Test(.enabled(if: TestServer.postgres != nil))
    func aParentTableIsNotScannedForEachPart() async throws {
        try await onTable(.postgres) { scene in
            let measures: [ReadingMeasure] = [.withoutParent(ParentKey(columns: ["product"], parent: scene.parent, key: ["id"]))]
            let plans = try await self.plans(scene, measures, size: 1000)
            let plan = try #require(plans.last)
            #expect(plan.contains(" on \(scene.parent.name) p"), "\(plan)")
            #expect(!plan.contains("Seq Scan"), "\(plan)")
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aPartitionedTableIsReadOnce(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let name = AlterationFixture.uniqueName("berry_read")
        try await AlterationFixture.run(AlterationFixture.config(.postgres, server), setup: [
            "CREATE TABLE \(name) (id INT NOT NULL, note TEXT) PARTITION BY RANGE (id)",
            "CREATE TABLE \(name)_1 PARTITION OF \(name) FOR VALUES FROM (0) TO (4000)",
            "CREATE TABLE \(name)_2 PARTITION OF \(name) FOR VALUES FROM (4000) TO (9000)",
            "CREATE TABLE \(name)_3 PARTITION OF \(name) FOR VALUES FROM (9000) TO (10000)",
            "INSERT INTO \(name) SELECT id, 'note ' || id FROM generate_series(0, 8999) AS id",
        ], cleanup: ["DROP TABLE IF EXISTS \(name)"]) { fixture in
            let table = TableRef(database: "public", name: name)
            var parts: [PagesOfTable.Part] = []
            for number in 1...3 {
                let size = try await fixture.rows("SELECT pg_relation_size('\(name)_\(number)') / current_setting('block_size')::int")
                let pages = try ReadingScene.number(in: size)
                parts.append(.init(table: TableRef(database: "public", name: "\(name)_\(number)"), pages: Int64(pages)))
            }
            let detail = try await ReadingScene.detail(table, fixture)
            let scene = ReadingScene(fixture: fixture, table: table, parent: table, detail: detail)
            let pages = PagesOfTable(parts: parts, rowsPerPage: 150)
            let key = try #require(ReadingKey(of: detail, driver: .postgres, version: "14", pages: pages))
            let statements = try ReadingStatements(
                TableReading(table: table, measures: [.rows, .filled("note")]), columns: detail.columns, key: key,
                dialect: fixture.session.dialect, driver: .postgres
            )
            #expect(pages.parts.count == 2)
            let read = try await scene.parts(statements, size: 1000)
            #expect(read.rows == 9000 && read.filled == 9000)
        }
    }
}
