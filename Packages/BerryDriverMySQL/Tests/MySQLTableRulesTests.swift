import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverMySQL

@Suite("Rules of a MySQL column from its catalog row")
struct MySQLColumnRulesTests {
    @Test(arguments: [
        ("auto_increment", "AUTO_INCREMENT", nil, false),
        ("DEFAULT_GENERATED on update CURRENT_TIMESTAMP(3)", nil, "CURRENT_TIMESTAMP(3)", false),
        ("on update current_timestamp(), INVISIBLE", nil, "current_timestamp()", true),
        ("", nil, nil, false),
    ] as [(String, String?, String?, Bool)])
    func extrasAreToldApart(extra: String, identity: String?, onUpdate: String?, isInvisible: Bool) {
        let facts = MySQLIntrospector.column("a", collation: nil, comment: "", extra: extra, expression: "")
        #expect(facts.identity == identity && facts.onUpdate == onUpdate && facts.isInvisible == (isInvisible ? true : nil))
        #expect(facts.comment == nil && facts.generation == nil)
    }

    @Test func aGeneratedColumnWithoutItsExpressionSaysSo() {
        let known = MySQLIntrospector.column("a", collation: nil, comment: "c", extra: "STORED GENERATED", expression: "`b` + 1")
        #expect(known.generation == .stored)
        #expect(known.expression == "`b` + 1")
        #expect(known.comment == "c")
        #expect(known.unknown == nil)
        let hidden = MySQLIntrospector.column("a", collation: nil, comment: nil, extra: "VIRTUAL GENERATED", expression: nil)
        #expect(hidden.generation == .virtual && hidden.unknown == ["expression"])
    }

    /// What the server does with each check of
    /// `(a int CHECK (a > 0), b int CHECK (a < b), CONSTRAINT pair CHECK (a < c))`
    /// when a column goes. Nil is left to the plan, which knows what else goes.
    @Test func whichChecksGoWithAColumnDependsOnTheServer() {
        var alone = TableRules.Constraint(name: "a", kind: .check, definition: "`a` > 0")
        var ofB = TableRules.Constraint(name: "b", kind: .check, definition: "`a` < `b`")
        let pair = TableRules.Constraint(name: "pair", kind: .check, definition: "`a` < `c`")
        func outcomes(isMariaDB: Bool, namesLevel: Bool) -> [String: ColumnDependent.Outcome?] {
            let found = TableRules(constraints: [alone, ofB, pair]).dependents(of: ["a", "b", "c"], quotesNames: true)
            let settled = MySQLIntrospector.settled(found, of: ["a", "b", "c"], isMariaDB: isMariaDB, namesLevel: namesLevel)
            return Dictionary(uniqueKeysWithValues: settled.map { ("\($0.name) of \($0.column)", $0.outcome) })
        }
        #expect(outcomes(isMariaDB: false, namesLevel: false) == [
            "a of a": .removed, "b of a": .refused, "b of b": .refused, "pair of a": .refused, "pair of c": .refused,
        ])
        // A check of the table can be called like a column.
        #expect(outcomes(isMariaDB: true, namesLevel: false) == [
            "a of a": nil, "b of a": .unsettled, "b of b": .unsettled, "pair of a": nil, "pair of c": nil,
        ])
        alone.columns = ["a"]
        ofB.columns = ["b"]
        #expect(outcomes(isMariaDB: true, namesLevel: true) == [
            "a of a": .removed, "b of a": nil, "b of b": .removed, "pair of a": nil, "pair of c": nil,
        ])
        let unread = ColumnDependent(column: "a", kind: .constraint, name: "x", isCertain: false)
        #expect(MySQLIntrospector.settled([unread], of: ["a"], isMariaDB: true, namesLevel: true).map(\.outcome) == [.unsettled])
    }

    /// The mode decides what happens to a value that no longer fits.
    @Test(arguments: [
        ("STRICT_TRANS_TABLES,NO_ENGINE_SUBSTITUTION", false), ("ANSI,STRICT_ALL_TABLES", false), ("NO_ENGINE_SUBSTITUTION", true), ("", true),
    ])
    func strictModeIsRead(mode: String, replacesValues: Bool) {
        let sql = "CREATE TABLE `t` (\n  `a` int DEFAULT NULL\n) ENGINE=InnoDB"
        let columns = MySQLIntrospector.columnDefinitions(in: sql, mode: mode, timestampsAreImplicit: false)
        #expect(columns.map(\.replacesValues) == [replacesValues])
        #expect(columns.map(\.obstacle) == [nil])
    }

    /// As SHOW CREATE TABLE of MySQL 8.4 and MariaDB 11.8 writes them.
    @Test func whatFollowsTheColumnsOfAnIndexIsRead() throws {
        let sql = """
            CREATE TABLE `t` (
              `a` int NOT NULL,
              `b (x)` varchar(20) DEFAULT NULL,
              PRIMARY KEY (`a`) USING BTREE,
              UNIQUE KEY `plain` (`a`,`b (x)`),
              KEY `noted` (`b (x)`(3)) COMMENT 'why (b)',
              KEY `hidden` ((lower(`b (x)`))) /*!80000 INVISIBLE */,
              KEY `unused` (`a`) USING BTREE KEY_BLOCK_SIZE=4 IGNORED
            ) ENGINE=InnoDB
            """
        let table = try #require(CreateTableText(sql, quotesNames: true))
        #expect(MySQLIntrospector.indexProperties(in: table) == [
            "noted": ["COMMENT 'why (b)'"], "hidden": ["INVISIBLE"], "unused": ["KEY_BLOCK_SIZE=4 IGNORED"],
        ])
    }

    /// `t_chk_1` and `off` as MySQL writes them, the others as MariaDB does.
    @Test func theChecksAreReadFromTheText() throws {
        let sql = """
            CREATE TABLE `t` (
              `a` int DEFAULT NULL,
              `b` int DEFAULT NULL CHECK (`b` > 0),
              CONSTRAINT `t_chk_1` CHECK ((`a` > 0)),
              CONSTRAINT `off` CHECK ((`a` < 9)) /*!80016 NOT ENFORCED */,
              CONSTRAINT `text` CHECK (`a` <> ')' or `a` = 'it''s, (')
            ) ENGINE=InnoDB
            """
        let table = try #require(CreateTableText(sql, quotesNames: true))
        #expect(MySQLIntrospector.checks(in: table) == [
            TableCheck(name: nil, condition: "`b` > 0", ownColumn: "b"),
            TableCheck(name: "t_chk_1", condition: "(`a` > 0)"),
            TableCheck(name: "off", condition: "(`a` < 9)", extras: ["NOT ENFORCED"]),
            TableCheck(name: "text", condition: "`a` <> ')' or `a` = 'it''s, ('"),
        ])
    }
}

/// Runs on every MySQL and MariaDB server that is set; skipped when none is.
@Suite("Rules of a table on MySQL and MariaDB", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLTableRulesTests {
    private static let database = "bd_rules"

    private func ref(_ name: String) -> TableRef { TableRef(database: Self.database, name: name) }

    @Test(arguments: TestServer.mysqlFamily)
    func everyRuleIsRead(server: TestServer) async throws {
        let connection = try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "rules", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        func exec(_ statements: [String]) async throws {
            for sql in statements { for try await _ in connection.execute(sql) {} }
        }
        let drop = "DROP DATABASE IF EXISTS \(Self.database)"
        do {
            try await exec([
                drop, "CREATE DATABASE \(Self.database) CHARACTER SET utf8mb4", "USE \(Self.database)",
                "CREATE TABLE p (a int, b int, PRIMARY KEY (b, a))",
                """
                CREATE TABLE t (
                    id int NOT NULL AUTO_INCREMENT PRIMARY KEY, x varchar(20) CHARACTER SET latin1 COLLATE latin1_bin COMMENT 'it''s',
                    y int, z int, twice varchar(30) AS (concat(x, 'a')) STORED,
                    seen timestamp NULL DEFAULT NULL ON UPDATE CURRENT_TIMESTAMP,
                    CONSTRAINT positive CHECK (x <> 'q'), CONSTRAINT pair UNIQUE (y, x),
                    KEY parts (x(5) DESC, y),
                    CONSTRAINT up FOREIGN KEY (y, z) REFERENCES p (b, a) ON DELETE CASCADE ON UPDATE SET NULL)
                """,
                "CREATE VIEW v AS SELECT id FROM t",
            ])
            let introspector = try #require(connection.introspector as? any TableRulesReading)
            let all = try await introspector.tableRules([ref("t"), ref("v"), ref("p"), ref("gone")])
            #expect(Set(all.keys) == Set(["t", "v", "p"].map(ref)))
            #expect(all[ref("v")]?.viewText?.lowercased().contains("select") == true)

            let table = try #require(all[ref("t")])
            let columns = Dictionary(uniqueKeysWithValues: table.columns.map { ($0.name, $0) })
            #expect(columns["id"]?.identity == "AUTO_INCREMENT")
            #expect(columns["x"]?.collation == "latin1_bin" && columns["x"]?.comment == "it's")
            #expect(columns["twice"]?.generation == .stored && columns["twice"]?.collation == nil)
            // The character set in front of a text is the session's.
            let expression = try #require(columns["twice"]?.expression)
            #expect(expression.hasPrefix("concat(`x`,") && expression.hasSuffix("'a')") && !expression.contains("\\"))
            #expect(columns["seen"]?.onUpdate?.uppercased().hasPrefix("CURRENT_TIMESTAMP") == true)

            let constraints = Dictionary(uniqueKeysWithValues: table.constraints.map { ($0.name ?? "", $0) })
            #expect(Set(constraints.keys) == ["PRIMARY", "positive", "pair"])
            #expect(constraints["PRIMARY"]?.kind == .primaryKey && constraints["pair"]?.columns == ["y", "x"])
            let check = try #require(constraints["positive"]?.definition)
            #expect(check.contains("`x` <> ") && check.contains("'q'") && !check.contains("\\"))

            let index = try #require(table.indexes.first { $0.name == "parts" })
            #expect(index.method == "BTREE" && !index.isUnique && index.isValid == nil)
            #expect(index.parts == [.init("x", options: "(5) DESC"), .init("y")])

            let key = try #require(table.foreignKeys.first)
            #expect(key.name == "up" && key.columns == ["y", "z"] && key.referencedColumns == ["b", "a"])
            #expect(key.onDelete == "CASCADE" && key.onUpdate == "SET NULL")
        } catch {
            try? await exec([drop])
            await connection.close()
            throw error
        }
        try await exec([drop])
        await connection.close()
    }
}
