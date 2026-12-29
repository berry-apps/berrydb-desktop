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

    @Test func theOptionsOfAViewAreNamedUnlessTheyAreTheUsualOnes() {
        #expect(MySQLIntrospector.viewOptions(check: "NONE", security: "DEFINER").isEmpty)
        let both = MySQLIntrospector.viewOptions(check: "CASCADED", security: "INVOKER")
        #expect(both == ["SQL SECURITY INVOKER", "WITH CASCADED CHECK OPTION"])
    }

    /// No two defaults that mean something else have one text.
    @Test(arguments: [
        ("uuid()", "varchar(36)", "", "'uuid()'"), ("uuid()", "varchar(36)", "DEFAULT_GENERATED", "(uuid())"),
        ("(uuid())", "varchar(36)", "", "'(uuid())'"), ("concat(_utf8mb4\\'a\\')", "varchar(9)", "DEFAULT_GENERATED", "(concat(_utf8mb4'a'))"),
        ("it's", "varchar(9)", "", "'it''s'"), ("\\", "varchar(9)", "", "'\\\\'"), ("", "varchar(9)", "", "''"),
        ("0", "int", "", "'0'"), ("b'1'", "bit(1)", "", "b'1'"),
        ("0x6162", "varbinary(4)", "", "0x6162"), ("0xFF", "binary(2)", "", "0xFF"), ("", "varbinary(4)", "", "''"), ("0x41", "varchar(4)", "", "'0x41'"),
        // Each followed by a combining mark, with which it is one `Character`.
        ("a'\u{301}\\\u{301}", "varchar(9)", "", "'a''\u{301}\\\\\u{301}'"),
        // Marked from 8.0 on.
        ("CURRENT_TIMESTAMP", "datetime", "", "CURRENT_TIMESTAMP"), ("CURRENT_TIMESTAMP", "datetime", "DEFAULT_GENERATED", "CURRENT_TIMESTAMP"),
        ("CURRENT_TIMESTAMP(3)", "timestamp(3)", "DEFAULT_GENERATED on update CURRENT_TIMESTAMP(3)", "CURRENT_TIMESTAMP(3)"),
        ("CURRENT_TIMESTAMP", "varchar(30)", "", "'CURRENT_TIMESTAMP'"), ("now()", "datetime", "DEFAULT_GENERATED", "(now())"),
        ("2026-01-01 00:00:00", "datetime", "", "'2026-01-01 00:00:00'"),
    ])
    func aTextAndAnExpressionAreToldApart(value: String, type: String, extra: String, exact: String) {
        #expect(MySQLIntrospector.exactDefault(value, type: type, extra: extra, version: "8.4.11") == exact)
        #expect(MySQLIntrospector.exactDefault(value, type: type, extra: extra, version: "11.8.2-MariaDB-ubu2404") == nil)
        #expect(MySQLIntrospector.exactDefault(nil, type: type, extra: extra, version: "8.4.11") == nil)
    }

    /// The first text is what `information_schema` of MySQL 8 has, the second
    /// what SHOW CREATE TABLE writes and the server reads back.
    @Test(arguments: [
        (#"regexp_like(`code`,_utf8mb4\'^\\\\d+$\')"#, #"regexp_like(`code`,_utf8mb4'^\\d+$')"#),
        (#"(`name` <> _utf8mb4\'it\\\'s\')"#, #"(`name` <> _utf8mb4'it\'s')"#),
        (#"concat(`a`,_utf8mb4\'\\\\\\n\')"#, #"concat(`a`,_utf8mb4'\\\n')"#),
        (#"(`a` + 1)"#, "(`a` + 1)"), (#"\n\r\0\Z"#, "\n\r\0\u{1A}"), (#"\x\"#, #"\x\"#),
    ])
    func anExpressionIsReadWithoutTheEscapesOfTheCatalog(catalog: String, written: String) {
        #expect(MySQLIntrospector.unescapedExpression(catalog) == written)
        #expect(MySQLIntrospector.exactDefault(catalog, type: "varchar(9)", extra: "DEFAULT_GENERATED", version: "8.4.11") == "(\(written))")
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
    @Test func anErrorIsNotTheCommentOfATable() {
        func comment(_ text: String?, _ type: String, _ collation: String?) -> String? {
            MySQLIntrospector.tableComment(text, type: type, collation: collation)
        }
        #expect(comment("stock", "BASE TABLE", "utf8mb4_general_ci") == "stock" && comment("", "BASE TABLE", "utf8mb4_general_ci") == "")
        #expect(comment("stock", "SYSTEM VERSIONED", "utf8mb4_general_ci") == "stock")
        #expect(comment("VIEW", "VIEW", nil) == "" && comment("", "SYSTEM VIEW", "utf8mb3_general_ci") == "")
        // MariaDB 11.8.10, of a table or a view with a damaged file.
        #expect(comment("Incorrect information in file: './d/dmg.frm'", "BASE TABLE", nil) == nil)
    }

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

    @Test func aPrimaryKeyIsReadFromTheText() {
        func table(_ items: String) -> String { "CREATE TABLE `t` (\n  `a` int NOT NULL,\n  \(items)\n) ENGINE=InnoDB" }
        #expect(MySQLIntrospector.canHavePrimaryKey(table("PRIMARY KEY (`a`)")))
        #expect(!MySQLIntrospector.canHavePrimaryKey(table("UNIQUE KEY `PRIMARY KEY` (`a`)")))
        #expect(!MySQLIntrospector.canHavePrimaryKey(table("`b` int COMMENT 'PRIMARY KEY'")))
        #expect(MySQLIntrospector.canHavePrimaryKey("not understood"))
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
        #expect(MySQLIntrospector.checks(in: table).map(\.isEnforced) == [true, true, false, true])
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
                "CREATE TABLE plain (id int) ENGINE = MyISAM",
                """
                CREATE TABLE parted (id int, at int) PARTITION BY RANGE (at) SUBPARTITION BY HASH (id) SUBPARTITIONS 2
                    (PARTITION early VALUES LESS THAN (10), PARTITION late VALUES LESS THAN MAXVALUE)
                """,
                "CREATE VIEW v AS SELECT id FROM t",
                "CREATE SQL SECURITY INVOKER VIEW checked AS SELECT id FROM t WHERE id > 1 WITH LOCAL CHECK OPTION",
            ])
            let introspector = try #require(connection.introspector as? any TableRulesReading)
            let all = try await introspector.tableRules([ref("t"), ref("v"), ref("p"), ref("gone")])
            #expect(Set(all.keys) == Set(["t", "v", "p"].map(ref)))
            #expect(all[ref("v")]?.viewText?.lowercased().contains("select") == true && all[ref("v")]?.options == nil)
            let version = try await connection.queryAll("SELECT VERSION()").first?.text(0)
            #expect(all[ref("v")]?.viewRelease != nil && all[ref("v")]?.viewRelease == MySQLVersion.release(version))
            #expect(all[ref("t")]?.viewRelease == nil)
            let checked = try await introspector.tableRules([ref("checked")])
            #expect(checked[ref("checked")]?.options == ["SQL SECURITY INVOKER", "WITH LOCAL CHECK OPTION"])

            let plain = try await introspector.tableRules([ref("plain")])
            #expect(plain[ref("plain")]?.options == ["ENGINE = MyISAM"] && all[ref("t")]?.options == nil)
            // One option, however many partitions there are.
            let parted = try await introspector.tableRules([ref("parted"), ref("t")])
            #expect(parted[ref("parted")]?.options == ["PARTITION BY RANGE (`at`) SUBPARTITION BY HASH (`id`)"])

            let facts = try await #require(introspector as? any CatalogFactsReading).catalogFacts(scope: .schemas([Self.database]))
            #expect(facts.seesEverything && facts.collation == nil)

            let table = try #require(all[ref("t")])
            #expect(table.collation?.isEmpty == false && all[ref("v")]?.collation == nil)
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

    /// MariaDB leaves checks out for an account that may not read the whole
    /// database, and says nothing. Then they are not known, which is another
    /// answer than that there is none.
    @Test(arguments: TestServer.mysqlFamily)
    func anAccountThatMayOnlyReadGetsTheChecksOrHearsThatTheyAreNotKnown(server: TestServer) async throws {
        func connect(as user: String?, _ password: String?, to database: String?) async throws -> MySQLDriverConnection {
            try await MySQLDriverConnection(config: ConnectionConfig(
                driver: .mysql, name: "rules", host: server.host, port: server.port,
                username: user ?? server.username, password: password ?? server.password, database: database
            ))
        }
        func rules(for account: String) async throws -> [TableRef: TableRules] {
            let reader = try await connect(as: account, "berrypass", to: Self.database)
            do {
                let introspector = try #require(reader.introspector as? any TableRulesReading)
                let read = try await introspector.tableRules([ref("t"), ref("u"), ref("plain")])
                await reader.close()
                return read
            } catch {
                await reader.close()
                throw error
            }
        }
        let account = "bd_rules_reader", ofOneTable = "bd_rules_one"
        let owner = try await connect(as: nil, nil, to: server.database)
        func exec(_ statements: [String]) async throws {
            for sql in statements { for try await _ in owner.execute(sql) {} }
        }
        let drops = [
            "DROP DATABASE IF EXISTS \(Self.database)", "DROP USER IF EXISTS \(account)", "DROP USER IF EXISTS \(ofOneTable)",
        ]
        do {
            try await exec(drops + [
                "CREATE DATABASE \(Self.database)",
                "CREATE TABLE \(Self.database).t (a int PRIMARY KEY CHECK (a > 0), b int UNIQUE, CONSTRAINT pair CHECK (a < b))",
                "CREATE TABLE \(Self.database).u (a int, b int, CONSTRAINT pair_u CHECK (a <> b))",
                "CREATE TABLE \(Self.database).plain (a int)",
                "CREATE USER \(account) IDENTIFIED BY 'berrypass'",
                "GRANT SELECT ON \(Self.database).* TO \(account)",
                "CREATE USER \(ofOneTable) IDENTIFIED BY 'berrypass'",
                "GRANT SELECT ON \(Self.database).t TO \(ofOneTable)",
            ])
            let all = try await rules(for: account)
            let checks = try #require(all[ref("t")]).constraints.filter { $0.kind == .check }
            #expect(checks.count == 2 && checks.allSatisfy { $0.definition != nil && $0.unknown == nil })
            #expect(checks.first { $0.name == "pair" }?.definition?.contains("`a` < `b`") == true)
            #expect(all[ref("u")]?.constraints.map(\.name) == ["pair_u"])
            #expect(all.count == 3 && all.values.allSatisfy { $0.unknown == nil })

            let isMariaDB = server.label.contains("MARIADB")
            let one = try await rules(for: ofOneTable)
            #expect(Set(one.keys) == [ref("t")])
            let kinds = try #require(one[ref("t")]).constraints.map(\.kind)
            #expect(kinds.filter { $0 == .check }.count == (isMariaDB ? 0 : 2))
            // From the indexes, which every reader of the table is told.
            #expect(kinds.contains(.primaryKey) && kinds.contains(.unique))
            #expect(one[ref("t")]?.unknown == (isMariaDB ? ["checks"] : nil))
        } catch {
            try? await exec(drops)
            await owner.close()
            throw error
        }
        try await exec(drops)
        await owner.close()
    }

    /// MariaDB leaves the keys of a table out for an account with rights on
    /// single columns, and lists them for a right to the table, to its
    /// database or by a role. Only the first can say nothing of a key.
    @Test(arguments: TestServer.mysqlFamily)
    func aMissingPrimaryKeyIsTheAnswerOnlyWhereItWouldBeListed(server: TestServer) async throws {
        func connect(as user: String?, to database: String?) async throws -> MySQLDriverConnection {
            try await MySQLDriverConnection(config: ConnectionConfig(
                driver: .mysql, name: "keys", host: server.host, port: server.port,
                username: user ?? server.username, password: user == nil ? server.password : "berrypass", database: database
            ))
        }
        let isMariaDB = server.label.contains("MARIADB")
        let grants = [
            "bd_rules_column": ["GRANT SELECT (b) ON \(Self.database).keyed TO", "GRANT SELECT (b) ON \(Self.database).plain TO"],
            "bd_rules_table": ["GRANT SELECT ON \(Self.database).keyed TO", "GRANT SELECT ON \(Self.database).plain TO"],
            "bd_rules_schema": ["GRANT SELECT ON \(Self.database).* TO"], "bd_rules_server": ["GRANT SELECT ON *.* TO"],
            "bd_rules_member": ["GRANT bd_rules_role TO"],
        ]
        let owner = try await connect(as: nil, to: server.database)
        func exec(_ statements: [String]) async throws {
            for sql in statements { for try await _ in owner.execute(sql) {} }
        }
        let users = grants.keys.sorted()
        let drops = ["DROP DATABASE IF EXISTS \(Self.database)"] + users.map { "DROP USER IF EXISTS \($0)" }
            + ["DROP ROLE IF EXISTS bd_rules_role"]
        do {
            try await exec(drops + [
                "CREATE DATABASE \(Self.database)",
                "CREATE TABLE \(Self.database).keyed (a int PRIMARY KEY, b int, KEY by_b (b))",
                "CREATE TABLE \(Self.database).plain (a int, b int)",
                "CREATE ROLE bd_rules_role", "GRANT SELECT ON \(Self.database).* TO bd_rules_role",
            ])
            for user in users {
                try await exec(["CREATE USER \(user) IDENTIFIED BY 'berrypass'"] + (grants[user] ?? []).map { "\($0) \(user)" })
            }
            try await exec(["SET DEFAULT ROLE bd_rules_role \(isMariaDB ? "FOR" : "TO") bd_rules_member"])
            for user in users {
                let reader = try await connect(as: user, to: Self.database)
                do {
                    let introspector = try #require(reader.introspector as? any TableRulesReading)
                    let read = try await introspector.tableRules([ref("keyed"), ref("plain")])
                    let keyed = try #require(read[ref("keyed")]), plain = try #require(read[ref("plain")])
                    let isHidden = isMariaDB && user == "bd_rules_column"
                    #expect(keyed.constraints.contains { $0.kind == .primaryKey } == !isHidden, "\(user)")
                    #expect(keyed.unknown?.contains("constraints") ?? false == isHidden, "\(user)")
                    #expect(plain.unknown?.contains("constraints") ?? false == isHidden, "\(user)")
                    #expect(keyed.isBeyondLooks == nil && plain.isBeyondLooks == nil, "\(user)")

                    // A reading that has asked for as many tables as it may.
                    let late = try await introspector.tableRules([ref("plain")], looks: TableLooks(0))[ref("plain")]
                    if user == "bd_rules_column" { #expect(late?.isBeyondLooks == (isMariaDB ? true : nil) && late?.unknown == plain.unknown) }
                    if ["bd_rules_schema", "bd_rules_server"].contains(user) { #expect(late?.isBeyondLooks == nil, "\(user)") }
                } catch {
                    await reader.close()
                    throw error
                }
                await reader.close()
            }
        } catch {
            try? await exec(drops)
            await owner.close()
            throw error
        }
        try await exec(drops)
        await owner.close()
    }

    /// A MERGE table cannot be opened once a table that it is made of has
    /// other columns. From version 8.0 on MySQL is asked only of MyISAM, which
    /// needs damaged files.
    @Test(arguments: TestServer.mysqlFamily.filter { $0.label.contains("MARIADB") })
    func aTableThatCannotBeOpenedHasNoNumbersAndKeepsItsComment(server: TestServer) async throws {
        let connection = try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "unopened", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        func exec(_ statements: [String]) async throws {
            for sql in statements { for try await _ in connection.execute(sql) {} }
        }
        let drop = "DROP DATABASE IF EXISTS \(Self.database)"
        do {
            try await exec([
                drop, "CREATE DATABASE \(Self.database)", "USE \(Self.database)", "CREATE TABLE part (id int) ENGINE = MyISAM",
                "CREATE TABLE whole (id int) ENGINE = MERGE UNION = (part) COMMENT = 'stock'",
            ])
            let introspector = try #require(connection.introspector as? any TableRulesReading)
            let commented = try await introspector.tableRules([ref("whole"), ref("part")])
            #expect(commented[ref("whole")]?.comment == "stock" && commented[ref("part")]?.comment == "")
            let opened = try await connection.introspector.tableStats(ref("whole"))
            #expect(opened.estimatedRowCount == 0 && opened.comment == "stock")
            try await exec(["ALTER TABLE part ADD extra int"])
            let found = try await connection.introspector.tableStats(ref("whole"))
            #expect(found.estimatedRowCount == nil && found.sizeBytes == nil && found.comment == nil)
            guard case .failed(let words)? = found.rowEvidence.reason else { throw ConformanceFailure("\(found.rowEvidence)") }
            #expect(!words.isEmpty && words != "stock")
            // The rules read no numbers, so they have the comment all the same,
            // and the table beside it has no error for one.
            let unopened = try await introspector.tableRules([ref("whole"), ref("part")])
            #expect(unopened[ref("whole")]?.comment == "stock" && unopened[ref("part")]?.comment == "")
        } catch {
            try? await exec([drop])
            await connection.close()
            throw error
        }
        try await exec([drop])
        await connection.close()
    }

    @Test(arguments: TestServer.mysqlFamily)
    func aDefaultIsReadAsSQL(server: TestServer) async throws {
        let connection = try await MySQLDriverConnection(config: ConnectionConfig(
            driver: .mysql, name: "defaults", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        func exec(_ statements: [String]) async throws {
            for sql in statements { for try await _ in connection.execute(sql) {} }
        }
        let drop = "DROP DATABASE IF EXISTS \(Self.database)"
        do {
            try await exec([
                drop, "CREATE DATABASE \(Self.database) CHARACTER SET utf8mb4",
                """
                CREATE TABLE \(Self.database).d (
                    a varchar(36) DEFAULT 'uuid()', b varchar(36) DEFAULT (uuid()), c datetime DEFAULT CURRENT_TIMESTAMP,
                    e bit(1) DEFAULT b'1', f varchar(9) DEFAULT 'it''s', g int)
                """,
            ])
            let version = try await connection.queryAll("SELECT VERSION()").first?.first?.displayString ?? ""
            let one = try await connection.introspector.tableDetail(ref("d")).columns
            let many = try #require(try await connection.introspector.tableDetails([ref("d")]).first).columns
            #expect(one.map(\.exactDefault) == many.map(\.exactDefault))
            let written = one.map { $0.exactDefault ?? $0.defaultValue }
            #expect(written[0] == "'uuid()'" && written[1] != written[0])
            if !version.contains("MariaDB") {
                #expect(written == ["'uuid()'", "(uuid())", "CURRENT_TIMESTAMP", "b'1'", "'it''s'", nil])
            }
        } catch {
            try? await exec([drop])
            await connection.close()
            throw error
        }
        try await exec([drop])
        await connection.close()
    }
}
