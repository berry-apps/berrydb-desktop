import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Statements that read a table")
struct ReadingStatementsTests {
    /// The lines of orders, with the types as the catalog of the engine names
    /// them: an integer and a text make the key.
    private static func columns(_ driver: DriverID) -> [ColumnInfo] {
        let number = driver == .postgres ? "integer" : "int"
        func text(_ name: String, _ length: Int, isNullable: Bool = false) -> ColumnInfo {
            guard driver == .sqlserver else {
                return column(name, "\(driver == .postgres ? "character varying" : "varchar")(\(length))", isNullable: isNullable)
            }
            return ColumnInfo(
                name: name, declaredType: "varchar", isNullable: isNullable, defaultValue: nil, isPrimaryKey: false,
                exactType: "varchar(\(length))"
            )
        }
        return [column("shop", number), text("code", 20), text("note", 400, isNullable: true), column("product", number, isNullable: true)]
    }
    private static let measures: [ReadingMeasure] = [
        .rows, .filled("note"), .longest("note"), .values("note", atMost: 20),
        .withoutParent(ParentKey(columns: ["product"], parent: TableRef(database: "app", name: "product"), key: ["id"])),
    ]
    private static let drivers: [DriverID] = [.postgres, .mysql, .sqlserver, .sqlite, .libsql]
    private static let first = ReadingMark(place: .key([.int(7), .text("K-1")]))
    private static let second = ReadingMark(place: .key([.int(9), .text("K-2")]))
    /// Marks of a key of one column.
    private static let seven = ReadingMark(place: .key([.int(7)]))
    private static let nine = ReadingMark(place: .key([.int(9)]))

    private static func column(_ name: String, _ type: String, isNullable: Bool = false, isPrimaryKey: Bool = false) -> ColumnInfo {
        ColumnInfo(name: name, declaredType: type, isNullable: isNullable, defaultValue: nil, isPrimaryKey: isPrimaryKey)
    }

    private static func statements(
        _ driver: DriverID, _ measures: [ReadingMeasure] = measures, key: ReadingKey? = .columns(["shop", "code"])
    ) throws -> ReadingStatements {
        let table = TableRef(database: driver == .sqlite || driver == .libsql ? nil : "app", name: "line")
        return try ReadingStatements(
            TableReading(table: table, measures: measures), columns: columns(driver), key: key, dialect: driver.testDialect, driver: driver
        )
    }

    /// The end of a part and its statements.
    private static func part(
        _ statements: ReadingStatements, after mark: ReadingMark?, upTo end: ReadingMark?
    ) -> [ReadingStatement] {
        let ask: [ReadingStatement] = if case .ask(let statement) = statements.end(ofPart: 1000, after: mark) { [statement] } else { [] }
        return ask + statements.part(size: 1000, after: mark, upTo: end)
    }

    private static func everyStatement(_ driver: DriverID) throws -> [ReadingStatement] {
        let byKey = try statements(driver)
        let parts = part(byKey, after: nil, upTo: first) + part(byKey, after: first, upTo: second) + part(byKey, after: second, upTo: nil)
        let numbered = try statements(driver, key: .columns(["shop"]))
        let spread = numbered.sample(rows: 5000, of: 1_000_000, between: 1...100).statements
        return byKey.whole(of: 5000) + byKey.sample(rows: 5000, of: 1_000_000).statements + byKey.sample(rows: 5000, of: nil).statements
            + parts + [numbered.span()].compactMap { $0 } + spread
    }

    // MARK: The text of each engine

    @Test func postgresReadsPagesForASampleAndARowValueForAPart() throws {
        let statements = try Self.statements(.postgres)
        let numbers = #"SELECT COUNT(*), COUNT(CASE WHEN c."note" IS NOT NULL THEN 1 END), MAX(LENGTH(c."note"::text)), "#
            + #"COUNT(CASE WHEN c."product" IS NOT NULL AND NOT EXISTS (SELECT 1 FROM "app"."product" AS p WHERE p."id" = c."product") THEN 1 END) FROM "#
        let table = #""app"."line" AS c"#
        func list(_ rows: String) -> String {
            #"SELECT r.v, COUNT(*) FROM (SELECT SUBSTR(c."note"::text, 1, 200) AS v FROM "# + rows + ") AS r WHERE r.v IS NOT NULL GROUP BY r.v LIMIT 21"
        }
        func some(_ clause: String) -> String { #"(SELECT c."note", c."product" FROM "# + table + " " + clause + ") AS c" }

        #expect(statements.whole(of: 99_999).map(\.sql) == [numbers + table, list(table)])
        let sample = statements.sample(rows: 5000, of: 1_000_000)
        let pages = some("TABLESAMPLE SYSTEM (0.500000) REPEATABLE (1) LIMIT 5000")
        #expect(sample.kind == .pages)
        #expect(sample.statements.map(\.sql) == [numbers + pages, list(pages)])
        #expect(statements.sample(rows: 5000, of: nil).statements.map(\.sql) == [numbers + some("LIMIT 5000"), list(some("LIMIT 5000"))])

        let order = #"ORDER BY c."shop", c."code""#
        let end = #"SELECT c."shop", c."code" FROM "# + table
        let after = #"WHERE (c."shop", c."code") > ($1, $2)"#
        let first = some(#"WHERE (c."shop", c."code") <= ($1, $2) "# + order + " LIMIT 1000")
        let middle = some(after + #" AND (c."shop", c."code") <= ($3, $4) "# + order + " LIMIT 1000")
        #expect(Self.part(statements, after: nil, upTo: Self.first).map(\.sql) == [
            end + " " + order + " LIMIT 1 OFFSET 999", numbers + first, list(first),
        ])
        #expect(Self.part(statements, after: Self.first, upTo: Self.second).map(\.sql) == [
            end + " " + after + " " + order + " LIMIT 1 OFFSET 999", numbers + middle, list(middle),
        ])
        #expect(Self.part(statements, after: Self.second, upTo: nil).map(\.sql).dropFirst() == [
            numbers + table + " " + after, list(table + " " + after),
        ])
        let sent = try #require(Self.part(statements, after: Self.first, upTo: Self.second).last)
        #expect(sent.parameters == [.int(7), .text("K-1"), .int(9), .text("K-2")])

        // The rows between two values of one column need no limit.
        let single = Self.part(try Self.statements(.postgres, [.rows], key: .columns(["shop"])), after: Self.seven, upTo: Self.nine)
        #expect(single.map(\.sql) == [
            #"SELECT c."shop" FROM "app"."line" AS c WHERE c."shop" > $1 ORDER BY c."shop" LIMIT 1 OFFSET 999"#,
            #"SELECT COUNT(*) FROM "app"."line" AS c WHERE c."shop" > $1 AND c."shop" <= $2"#,
        ])
    }

    /// In order are the rows where the end is asked for, and SQL Server and
    /// pages have no statement for that.
    @Test func thePlansOfAPartAndOfItsEndAreChecked() throws {
        for driver in [DriverID.postgres, .mysql, .sqlite] {
            let statements = try Self.statements(driver, [.rows], key: .columns(["shop"]))
            guard case .ask(let end) = statements.end(ofPart: 1000, after: Self.seven) else {
                Issue.record("\(driver) does not ask for the end")
                continue
            }
            let checked = statements.toCheck(size: 1000, after: Self.seven, upTo: Self.nine)
            #expect(checked == [statements.part(size: 1000, after: Self.seven, upTo: Self.nine)[0], end])
        }
        let server = try Self.statements(.sqlserver, [.rows], key: .columns(["shop"]))
        #expect(server.toCheck(size: 1000, after: Self.seven, upTo: nil) == server.part(size: 1000, after: Self.seven, upTo: nil))
        let pages = PagesOfTable(parts: [.init(table: TableRef(name: "line"), pages: 25)], rowsPerPage: 100)
        let paged = try Self.statements(.postgres, [.rows], key: .pages(pages))
        let mark = ReadingMark(place: .page(part: 0, page: 10))
        #expect(paged.toCheck(size: 1000, after: mark, upTo: nil).count == 1)
    }

    @Test func postgresReadsPagesForAPart() throws {
        let pages = PagesOfTable(parts: [
            .init(table: TableRef(database: "app", name: "line_1"), pages: 25), .init(table: TableRef(database: "app", name: "none"), pages: 0),
            .init(table: TableRef(database: "app", name: "line_2"), pages: 5),
        ], rowsPerPage: 100)
        let statements = try Self.statements(.postgres, [.rows], key: .pages(pages))
        var mark: ReadingMark?
        var read: [ReadingStatement] = []
        repeat {
            guard case .known(let end) = statements.end(ofPart: 1000, after: mark) else { break }
            read += statements.part(size: 1000, after: mark, upTo: end)
            mark = end
        } while mark != nil && read.count < 10
        let one = #"SELECT COUNT(*) FROM ONLY "app"."line_1" AS c WHERE c.ctid >= $1 AND c.ctid < $2"#
        #expect(read.map(\.sql) == [one, one, one, one.replacingOccurrences(of: "line_1", with: "line_2")])
        #expect(read.map(\.parameters) == [
            [.text("(0,0)"), .text("(10,0)")], [.text("(10,0)"), .text("(20,0)")], [.text("(20,0)"), .text("(25,0)")],
            [.text("(0,0)"), .text("(5,0)")],
        ])
        let list = try Self.statements(.postgres, [.values("product", atMost: 5)], key: .pages(pages)).part(size: 1000, after: nil, upTo: nil)
        #expect(list.last?.sql == #"SELECT r.v, COUNT(*) FROM (SELECT c."product" AS v FROM ONLY "app"."line_1" AS c "#
            + #"WHERE c.ctid >= $1 AND c.ctid < $2) AS r WHERE r.v IS NOT NULL GROUP BY r.v LIMIT 6"#)
    }

    @Test func mySQLReadsAConditionWithOrAndRepeatsAValue() throws {
        let statements = try Self.statements(.mysql, [.filled("note")])
        let numbers = "SELECT COUNT(*), COUNT(CASE WHEN c.`note` IS NOT NULL THEN 1 END) FROM "
        let after = "(c.`shop` > ? OR (c.`shop` = ? AND c.`code` > ?))"
        let upTo = "(c.`shop` < ? OR (c.`shop` = ? AND c.`code` <= ?))"
        let order = "ORDER BY c.`shop`, c.`code`"
        let middle = Self.part(statements, after: Self.first, upTo: Self.second)
        #expect(middle.map(\.sql) == [
            "SELECT c.`shop`, c.`code` FROM `app`.`line` AS c WHERE \(after) \(order) LIMIT 1 OFFSET 999",
            numbers + "`app`.`line` AS c WHERE \(after) AND \(upTo)",
        ])
        #expect(middle.last?.parameters == [.int(7), .int(7), .text("K-1"), .int(9), .int(9), .text("K-2")])
        #expect(Self.part(statements, after: nil, upTo: Self.first).last?.sql == numbers + "`app`.`line` AS c WHERE \(upTo)")
        #expect(Self.part(statements, after: Self.second, upTo: nil).last?.sql == numbers + "`app`.`line` AS c WHERE \(after)")
        #expect(statements.whole().map(\.sql) == [numbers + "`app`.`line` AS c"])

        let halves = statements.sample(rows: 5000, of: 1_000_000)
        #expect(halves.kind == .firstAndLast)
        let firstEnd = "(SELECT c.`shop`, c.`code` FROM `app`.`line` AS c \(order) LIMIT 1 OFFSET 2499)"
        #expect(halves.statements.map(\.sql) == [order, "WHERE (c.`shop`, c.`code`) > \(firstEnd) ORDER BY c.`shop` DESC, c.`code` DESC"].map {
            numbers + "(SELECT c.`note` FROM `app`.`line` AS c \($0) LIMIT 2500) AS c"
        })
        #expect(statements.span() == nil)
        #expect(statements.sample(rows: 5000, of: nil).statements.map(\.sql) == [numbers + "(SELECT c.`note` FROM `app`.`line` AS c LIMIT 5000) AS c"])
    }

    @Test func mySQLSpreadsASampleOverAKeyOfOneNumber() throws {
        let statements = try Self.statements(.mysql, key: .columns(["shop"]))
        #expect(statements.span()?.sql == "SELECT (SELECT MIN(c.`shop`) FROM `app`.`line` AS c), (SELECT MAX(c.`shop`) FROM `app`.`line` AS c)")
        let numbers = "SELECT COUNT(*), COUNT(CASE WHEN c.`note` IS NOT NULL THEN 1 END), MAX(CHAR_LENGTH(c.`note`)), "
            + "COUNT(CASE WHEN c.`product` IS NOT NULL AND NOT EXISTS (SELECT 1 FROM `app`.`product` AS p WHERE p.`id` = c.`product`) THEN 1 END) FROM "
        func list(_ rows: String) -> String {
            "SELECT r.v, COUNT(*) FROM (SELECT SUBSTR(c.`note`, 1, 200) AS v FROM \(rows)) AS r WHERE r.v IS NOT NULL GROUP BY r.v LIMIT 21"
        }
        let place = "(SELECT c.`note`, c.`product` FROM `app`.`line` AS c WHERE c.`shop` >= ? AND c.`shop` < ? ORDER BY c.`shop` LIMIT 100) AS c"
        let spread = statements.sample(rows: 5000, of: 1_000_000, between: 1...100_000).statements
        #expect(spread.prefix(2).map(\.sql) == [numbers + place, list(place)])
        #expect(spread.prefix(2).map(\.parameters) == [[.int(1), .int(2000)], [.int(1), .int(2000)]])

        let between = "`app`.`line` AS c WHERE c.`shop` > ? AND c.`shop` <= ?"
        #expect(Self.part(statements, after: Self.seven, upTo: Self.nine).map(\.sql) == [
            "SELECT c.`shop` FROM `app`.`line` AS c WHERE c.`shop` > ? ORDER BY c.`shop` LIMIT 1 OFFSET 999", numbers + between, list(between),
        ])
    }

    @Test func aDecimalOfMySQLIsComparedAsOne() throws {
        let columns = [Self.column("price", "decimal(12,2)")]
        let statements = try ReadingStatements(
            TableReading(table: TableRef(name: "t"), measures: [.rows]), columns: columns, key: .columns(["price"]),
            dialect: DriverID.mysql.testDialect, driver: .mysql
        )
        let mark = try #require(try statements.mark(from: [.decimal("10.50")]))
        let read = statements.part(size: 10, after: mark, upTo: nil)
        #expect(read.map(\.sql) == ["SELECT COUNT(*) FROM `t` AS c WHERE c.`price` > CAST(? AS DECIMAL(12, 2))"])
        #expect(read.map(\.parameters) == [[.text("10.50")]])
    }

    /// The driver has no number for the largest ones, and another form for a
    /// date in the far future. A date with a month or day 0 is sent as it is:
    /// with a cast the server can take it for NULL and count no row.
    @Test(arguments: [
        ("bigint(20) unsigned", "18446744073709551615", "CAST(CAST(? AS CHAR) AS UNSIGNED)"), ("datetime", "9999-12-31 00:00:00", "?"),
        ("date", "2024-02-29", "?"), ("date", "2024-00-00", "?"), ("date", "0000-00-00", "?"),
        ("datetime(6)", "2024-01-00 00:00:00.000000", "?"),
    ])
    func aKeyOfMySQLIsReadAsText(type: String, value: String, sent: String) throws {
        let columns = [Self.column("k", type)]
        #expect(ReadingKey(of: Self.detail(columns, keys: [["k"]]), driver: .mysql) == .columns(["k"]))
        let statements = try ReadingStatements(
            TableReading(table: TableRef(name: "t"), measures: [.rows]), columns: columns, key: .columns(["k"]),
            dialect: DriverID.mysql.testDialect, driver: .mysql
        )
        let mark = try #require(try statements.mark(from: [.text(value)]))
        let read = Self.part(statements, after: mark, upTo: nil)
        #expect(read.map(\.sql) == [
            "SELECT CAST(c.`k` AS CHAR) FROM `t` AS c WHERE c.`k` > \(sent) ORDER BY c.`k` LIMIT 1 OFFSET 999",
            "SELECT COUNT(*) FROM `t` AS c WHERE c.`k` > \(sent)",
        ])
        #expect(read.map(\.parameters) == [[.text(value)], [.text(value)]])
    }

    @Test func sqlServerReadsAPartAndItsEndAtOnce() throws {
        let statements = try Self.statements(.sqlserver)
        let isMissing = "CASE WHEN c.[product] IS NOT NULL AND NOT EXISTS (SELECT 1 FROM [app].[product] AS p WHERE p.[id] = c.[product]) THEN 1 END"
        let fields = "CASE WHEN c.[note] IS NOT NULL THEN 1 END AS m0, LEN(CAST(c.[note] AS nvarchar(max)) + N'.') - 1 AS m1, \(isMissing) AS m2"
        let numbers = "SELECT COUNT_BIG(*), COUNT_BIG(r.m0), MAX(r.m1), COUNT_BIG(r.m2)"
        let table = "[app].[line] AS c"
        func list(_ rows: String) -> String { "SELECT TOP (21) r.v, COUNT_BIG(*) FROM (\(rows)) AS r WHERE r.v IS NOT NULL GROUP BY r.v" }
        let value = "SUBSTRING(c.[note], 1, 200) AS v"

        #expect(statements.whole(of: 5000).map(\.sql) == [numbers + " FROM (SELECT \(fields) FROM \(table)) AS r", list("SELECT \(value) FROM \(table)")])
        let pages = table + " TABLESAMPLE SYSTEM (0.500000 PERCENT) REPEATABLE (1)"
        let sample = statements.sample(rows: 5000, of: 1_000_000)
        #expect(sample.kind == .pagesUncommitted)
        #expect(sample.statements.map(\.sql) == [
            numbers + " FROM (SELECT TOP (5000) \(fields) FROM \(pages)) AS r", list("SELECT TOP (5000) \(value) FROM \(pages)"),
        ])

        #expect(statements.sample(rows: 5000, of: nil).statements.map(\.sql) == [
            numbers + " FROM (SELECT TOP (5000) \(fields) FROM \(table)) AS r", list("SELECT TOP (5000) \(value) FROM \(table)"),
        ])

        let ends = ", MAX(CASE WHEN r.n = 1000 THEN r.k0 END), MAX(CASE WHEN r.n = 1000 THEN r.k1 END)"
        let keys = ", c.[shop] AS k0, c.[code] AS k1, ROW_NUMBER() OVER (ORDER BY c.[shop], c.[code]) AS n"
        func part(_ rows: String) -> [String] {
            let order = " ORDER BY c.[shop], c.[code]"
            return [
                numbers + ends + " FROM (SELECT TOP (1000) \(fields)\(keys) FROM \(rows)\(order)) AS r",
                list("SELECT TOP (1000) \(value) FROM \(rows)\(order)"),
            ]
        }
        let read = "SELECT c.[shop], c.[code], c.[note], c.[product] FROM \(table) WHERE"
        let shop = "CAST(@p1 AS int)", code = "CAST(@p2 AS varchar(20))"
        let after = "(\(read) c.[shop] = \(shop) AND c.[code] > \(code) UNION ALL \(read) c.[shop] > \(shop)) AS c"
        #expect(statements.end(ofPart: 1000, after: Self.first) == .inPart)
        #expect(statements.part(size: 1000, after: nil, upTo: nil).map(\.sql) == part(table))
        let middle = statements.part(size: 1000, after: Self.first, upTo: nil)
        #expect(middle.map(\.sql) == part(after))
        #expect(middle.map(\.parameters) == [[.int(7), .text("K-1")], [.int(7), .text("K-1")]])
        #expect(middle.first?.binding == [
            TypedParameter(name: "@p1", type: .integer, value: .int(7)), TypedParameter(name: "@p2", type: .text, value: .text("K-1")),
        ])

        let single = try Self.statements(.sqlserver, [.rows], key: .columns(["shop"])).part(size: 1000, after: Self.seven, upTo: nil)
        #expect(single.map(\.sql) == [
            "SELECT COUNT_BIG(*), MAX(CASE WHEN r.n = 1000 THEN r.k0 END) FROM (SELECT TOP (1000) c.[shop] AS k0, "
                + "ROW_NUMBER() OVER (ORDER BY c.[shop]) AS n FROM \(table) WHERE c.[shop] > \(shop) ORDER BY c.[shop]) AS r",
        ])
    }

    @Test func sqliteReadsByTheNumberOfTheRow() throws {
        let statements = try Self.statements(.sqlite, [.longest("note")], key: .rowID("_rowid_"))
        let numbers = #"SELECT COUNT(*), MAX(LENGTH(c."note")) FROM "#
        #expect(Self.part(statements, after: Self.seven, upTo: Self.nine).map(\.sql) == [
            #"SELECT c."_rowid_" FROM "line" AS c WHERE c."_rowid_" > ?1 ORDER BY c."_rowid_" LIMIT 1 OFFSET 999"#,
            numbers + #""line" AS c WHERE c."_rowid_" > ?1 AND c."_rowid_" <= ?2"#,
        ])
        #expect(statements.span()?.sql == #"SELECT (SELECT MIN(c."_rowid_") FROM "line" AS c), (SELECT MAX(c."_rowid_") FROM "line" AS c)"#)

        let spread = statements.sample(rows: 100, of: 1_000_000, between: 1...1_000_000)
        #expect(spread.kind == .spreadByKey && spread.statements.count == 50)
        let place = numbers + #"(SELECT c."note" FROM "line" AS c WHERE c."_rowid_" >= ?1 AND c."_rowid_" < ?2 ORDER BY c."_rowid_" LIMIT 2) AS c"#
        #expect(spread.statements.first?.sql == place)
        #expect(spread.statements.last?.sql == place.replacingOccurrences(of: "< ?2", with: "<= ?2"))
        #expect(spread.statements[1].parameters == [.int(20_000), .int(39_999)])
    }

    @Test func sqliteReadsARowValueForAPart() throws {
        let statements = try Self.statements(.sqlite)
        let numbers = #"SELECT COUNT(*), COUNT(CASE WHEN c."note" IS NOT NULL THEN 1 END), MAX(LENGTH(c."note")), "#
            + #"COUNT(CASE WHEN c."product" IS NOT NULL AND NOT EXISTS (SELECT 1 FROM "app"."product" AS p WHERE p."id" = c."product") THEN 1 END) FROM "#
        let table = #""line" AS c"#
        func both(_ rows: String) -> [String] {
            [numbers + rows, #"SELECT r.v, COUNT(*) FROM (SELECT SUBSTR(c."note", 1, 200) AS v FROM "# + rows + ") AS r WHERE r.v IS NOT NULL GROUP BY r.v LIMIT 21"]
        }
        func some(_ clause: String) -> String { #"(SELECT c."note", c."product" FROM "# + table + " " + clause + ") AS c" }
        #expect(statements.whole(of: 5000).map(\.sql) == both(table))

        let end = #"SELECT c."shop", c."code" FROM "# + table, order = #"ORDER BY c."shop", c."code""#
        let after = #"WHERE (c."shop", c."code") > (?1, ?2)"#
        #expect(Self.part(statements, after: nil, upTo: Self.first).map(\.sql)
            == [end + " " + order + " LIMIT 1 OFFSET 999"] + both(table + #" WHERE (c."shop", c."code") <= (?1, ?2)"#))
        #expect(Self.part(statements, after: Self.first, upTo: Self.second).map(\.sql)
            == [end + " " + after + " " + order + " LIMIT 1 OFFSET 999"] + both(table + " " + after + #" AND (c."shop", c."code") <= (?3, ?4)"#))
        #expect(Self.part(statements, after: Self.second, upTo: nil).dropFirst().map(\.sql) == both(table + " " + after))

        let halves = statements.sample(rows: 5000, of: 1_000_000)
        #expect(halves.kind == .firstAndLast)
        #expect(halves.statements.map(\.sql)
            == both(some(order + " LIMIT 2500"))
                + both(some(#"WHERE (c."shop", c."code") > ("# + end + " " + order + #" LIMIT 1 OFFSET 2499) ORDER BY c."shop" DESC, c."code" DESC LIMIT 2500"#)))
        #expect(statements.sample(rows: 5000, of: nil).statements.map(\.sql) == both(some("LIMIT 5000")))
    }

    @Test func libSQLIsReadAsSQLite() throws {
        #expect(try Self.everyStatement(.libsql) == Self.everyStatement(.sqlite))
    }

    // MARK: What holds on every engine

    /// The server groups the whole table for them.
    @Test(arguments: drivers)
    func valuesOfALargeTableAreNotListedInOneGo(driver: DriverID) throws {
        let statements = try Self.statements(driver)
        let listed = statements.whole(of: ReadingStatements.rowsToList - 1)
        #expect(listed.count == 2 && listed.last?.answer == .values("note", atMost: 20))
        for estimate in [nil, ReadingStatements.rowsToList] {
            #expect(statements.whole(of: estimate) == Array(listed.prefix(1)))
        }
    }

    @Test(arguments: drivers)
    func everyStatementIsASelect(driver: DriverID) throws {
        for statement in try Self.everyStatement(driver) {
            #expect(SQLReadProof.isReadOnly([SQLLexer.lex(statement.sql, driver: driver)], driver: driver), "\(statement.sql)")
        }
    }

    @Test(arguments: drivers)
    func noValueStandsInTheText(driver: DriverID) throws {
        let statements = try Self.statements(driver)
        let mark = try #require(try statements.mark(from: [.int(424_242), .text("ann@example.com")]))
        let read = Self.part(statements, after: mark, upTo: mark)
        #expect(read.filter { $0.sql.contains("424242") || $0.sql.contains("ann@") }.isEmpty)
        #expect(read.filter { $0.parameters.contains(.text("ann@example.com")) }.count == read.count)
        var dumped = ""
        dump(mark, to: &dumped)
        #expect(["\(mark)", String(reflecting: mark), dumped].filter { $0.contains("424242") || $0.contains("ann@") }.isEmpty)
    }

    @Test func aSampleStaysWithinTheWholeRangeOfNumbers() throws {
        let statements = try Self.statements(.sqlite, [.rows], key: .rowID("rowid"))
        let widest = statements.sample(rows: 100, of: 1_000_000, between: Int64.min...Int64.max).statements
        #expect(widest.count == 50)
        #expect(widest.first?.parameters.first == .int(.min) && widest.last?.parameters.last == .int(.max))
        // Fewer numbers than places.
        let narrow = statements.sample(rows: 100, of: 1_000_000, between: 5...7).statements
        #expect(narrow.map(\.parameters) == [[.int(5), .int(6)], [.int(6), .int(7)], [.int(7), .int(7)]])
    }

    @Test func aMeasureThatTheColumnDoesNotHaveIsRefused() {
        let parent = ParentKey(columns: ["shop", "code"], parent: TableRef(name: "p"), key: ["id"])
        for measure in [.filled("none"), .longest("shop"), .values("note", atMost: 0), .withoutParent(parent)] as [ReadingMeasure] {
            #expect(throws: ReadingStatements.Refusal.measure(measure)) { try Self.statements(.postgres, [measure]) }
        }
    }

    /// What a column is said to take is what a reading of it accepts.
    @Test(arguments: drivers)
    func aColumnTakesWhatItIsSaidToTake(driver: DriverID) {
        let types = [
            "", "int", "bigint unsigned", "text", "character varying(20)", "varchar", "text[]", "json", "xml", "bytea", "blob", "varbinary",
            "geometry", "point", "vector(3)", "sql_variant", "timestamp", "date", "enum('a')", "mood",
        ]
        for type in types {
            let column = Self.column("c", type)
            func isAccepted(_ measure: ReadingMeasure) -> Bool {
                let reading = TableReading(table: TableRef(name: "t"), measures: [measure])
                return (try? ReadingStatements(reading, columns: [column], key: nil, dialect: driver.testDialect, driver: driver)) != nil
            }
            #expect(isAccepted(.longest("c")) == ReadingMeasure.canMeasureLength(of: column, on: driver), "\(type)")
            #expect(isAccepted(.values("c", atMost: 1)) == ReadingMeasure.canListValues(of: column, on: driver), "\(type)")
        }
    }

    @Test func aKeyThatWouldNotFindItsRowIsRefused() throws {
        let server = try Self.statements(.sqlserver)
        #expect(throws: ReadingStatements.Refusal.key) { try server.mark(from: [.int(1), .text("Đà")]) }
        #expect(throws: ReadingStatements.Refusal.key) { try server.mark(from: [.int(1), .null]) }
        #expect(try server.mark(from: [.null, .null]) == nil)
        #expect(try Self.statements(.postgres).mark(from: [.int(1), .text("Đà")]) != nil)
        #expect(throws: ReadingStatements.Refusal.key) { try Self.statements(.postgres, key: .pages(PagesOfTable(parts: [], rowsPerPage: 1))) }
    }

    /// A column of SQLite can hold one whatever its type is.
    @Test func aFloatingPointNumberIsAKeyOfSQLiteAlone() throws {
        let mark = try #require(try Self.statements(.sqlite).mark(from: [.double(0.1), .text("K-1")]))
        #expect(mark.place == .key([.double(0.1), .text("K-1")]))
        #expect(throws: ReadingStatements.Refusal.key) { try Self.statements(.sqlite).mark(from: [.double(.infinity), .text("K-1")]) }
        #expect(throws: ReadingStatements.Refusal.key) { try Self.statements(.postgres).mark(from: [.double(0.1), .text("K-1")]) }
    }

    // MARK: The key

    private static func detail(_ columns: [ColumnInfo], keys: [[String]]) -> TableDetail {
        TableDetail(
            ref: TableRef(name: "t"), columns: columns, indexes: [], foreignKeys: [],
            uniqueKeys: keys.map { UniqueKey(name: nil, columns: $0) }
        )
    }

    @Test func aNullableUniqueIndexIsNoKey() {
        let columns = [Self.column("mail", "text", isNullable: true), Self.column("code", "text")]
        #expect(ReadingKey(of: Self.detail(columns, keys: [["mail"]]), driver: .postgres) == nil)
        #expect(ReadingKey(of: Self.detail(columns, keys: [["code", "mail"]]), driver: .postgres) == nil)
        #expect(ReadingKey(of: Self.detail(columns, keys: [["mail"], ["code"]]), driver: .postgres) == .columns(["code"]))
    }

    /// The server would sort all rows behind a mark for each part.
    @Test func anIndexThatIsNotInTheOrderOfItsColumnsIsNoKey() {
        let columns = [Self.column("a", "int", isPrimaryKey: true), Self.column("b", "int", isPrimaryKey: true), Self.column("code", "int")]
        let mixed = UniqueKey(name: "PRIMARY", columns: ["a", "b"], isUnordered: true)
        func key(_ keys: [UniqueKey]) -> ReadingKey? {
            ReadingKey(
                of: TableDetail(ref: TableRef(name: "t"), columns: columns, indexes: [], foreignKeys: [], uniqueKeys: keys), driver: .mysql
            )
        }
        #expect(key([mixed]) == nil)
        #expect(key([mixed, UniqueKey(name: "code", columns: ["code"])]) == .columns(["code"]))
    }

    @Test func anIndexThatTheServerDoesNotUseIsNoKey() {
        let columns = [Self.column("code", "int"), Self.column("a", "int"), Self.column("b", "int")]
        let detail = TableDetail(
            ref: TableRef(name: "t"), columns: columns, indexes: [], foreignKeys: [],
            uniqueKeys: [UniqueKey(name: "hidden", columns: ["code"]), UniqueKey(name: "used", columns: ["a", "b"])]
        )
        var hidden = TableRules.Index(name: "hidden", method: "BTREE", isUnique: true, parts: [.init("code")])
        hidden.isValid = false
        let used = TableRules.Index(name: "used", method: "BTREE", isUnique: true, parts: [.init("a"), .init("b")])
        #expect(ReadingKey(of: detail, driver: .mysql, rules: TableRules(indexes: [hidden, used])) == .columns(["a", "b"]))
        #expect(ReadingKey(of: detail, driver: .mysql) == .columns(["code"]))
    }

    /// The rows have no number, so the table is read by its primary key.
    @Test(arguments: [
        ("PRIMARY KEY (a, b)", true), ("PRIMARY KEY (a DESC, b DESC) ON CONFLICT FAIL", true), ("PRIMARY KEY (a ASC, b)", true),
        ("PRIMARY KEY (a, b DESC)", false), ("PRIMARY KEY (a DESC, b)", false), ("PRIMARY KEY (a COLLATE NOCASE, b)", false),
    ])
    func aPrimaryKeyOfSQLiteThatMixesDirectionsIsNoKey(key: String, isInOrder: Bool) throws {
        let definition = try #require(SQLiteTableText("CREATE TABLE t (a TEXT, b INT, \(key)) WITHOUT ROWID"))
        let columns = [Self.column("a", "TEXT", isPrimaryKey: true), Self.column("b", "INT", isPrimaryKey: true)]
        let read = ReadingKey(of: Self.detail(columns, keys: [["a", "b"]]), driver: .sqlite, definition: definition)
        #expect(read == (isInOrder ? .columns(["a", "b"]) : nil))
    }

    /// The index of a constraint has a name that its key does not have.
    @Test(arguments: [("named", "named"), (nil, "sqlite_autoindex_t_2")] as [(String?, String)])
    func aUniqueIndexOfSQLiteThatMixesDirectionsIsNoKey(key: String?, index: String) {
        let detail = TableDetail(
            ref: TableRef(name: "t"), columns: [Self.column("a", "INT"), Self.column("b", "INT")], indexes: [], foreignKeys: [],
            uniqueKeys: [UniqueKey(name: key, columns: ["a", "b"])]
        )
        func read(_ first: String?, _ second: String?) -> ReadingKey? {
            let parts: [TableRules.Index.Part] = [.init("a", options: first), .init("b", options: second)]
            let rules = TableRules(indexes: [.init(name: index, method: nil, isUnique: true, parts: parts)])
            return ReadingKey(of: detail, driver: .sqlite, rules: rules)
        }
        #expect(read(nil, nil) == .columns(["a", "b"]) && read("DESC", "DESC") == .columns(["a", "b"]))
        #expect(read(nil, "DESC") == nil && read("COLLATE NOCASE", nil) == nil)
        // The server did not tell the index, so nothing is known of its order.
        #expect(ReadingKey(of: detail, driver: .sqlite) == nil)
        #expect(ReadingKey(of: detail, driver: .libsql, rules: TableRules(indexes: [])) == nil)
    }

    @Test func onlySQLiteIsAskedForTheTypeOfItsLargestKey() throws {
        #expect(try Self.statements(.sqlite).typeOfLargestKey() == #"SELECT typeof(MAX(c."shop")) FROM "line" AS c"#)
        #expect(try Self.statements(.sqlite, key: .rowID("rowid")).typeOfLargestKey() == nil)
        #expect(try Self.statements(.mysql).typeOfLargestKey() == nil)
    }

    /// The order of the columns is that of the index.
    @Test func thePrimaryKeyComesFirst() {
        let columns = [
            Self.column("a", "int", isPrimaryKey: true), Self.column("b", "int", isPrimaryKey: true), Self.column("code", "int"),
        ]
        #expect(ReadingKey(of: Self.detail(columns, keys: [["code"], ["b", "a"]]), driver: .mysql) == .columns(["b", "a"]))
        #expect(ReadingKey(of: Self.detail(columns, keys: [["b", "code"], ["code"]]), driver: .mysql) == .columns(["code"]))
    }

    @Test(arguments: [
        (DriverID.postgres, "double precision"), (.postgres, "jsonb"), (.mysql, "enum('a','b')"), (.mysql, "timestamp"), (.mysql, "float"),
        (.sqlserver, "datetime"), (.sqlserver, "money"), (.sqlserver, "bit"), (.sqlite, "BLOB"),
    ])
    func aTypeThatIsReadInexactlyIsNoKey(driver: DriverID, type: String) {
        #expect(ReadingKey(of: Self.detail([Self.column("id", type)], keys: [["id"]]), driver: driver) == nil)
    }

    @Test(arguments: [("18.7", true), ("14.0 (Debian)", true), ("PostgreSQL 14.5", true), ("13.14", false), ("", false)])
    func aRangeOfPagesNeedsVersion14(version: String, isRead: Bool) {
        let pages = PagesOfTable(parts: [.init(table: TableRef(name: "t"), pages: 1)], rowsPerPage: 1)
        let key = ReadingKey(of: Self.detail([Self.column("id", "integer")], keys: [["id"]]), driver: .postgres, version: version, pages: pages)
        #expect(key == (isRead ? .pages(pages) : .columns(["id"])))
    }
}
