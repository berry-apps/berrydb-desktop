import Testing

@testable import BerryDriverKit

@Suite("Text of a CREATE TABLE statement")
struct CreateTableTextTests {
    private func column(_ definition: String) throws -> ColumnClauses {
        try #require(CreateTableText("CREATE TABLE `t` (\n  \(definition)\n) ENGINE=InnoDB", quotesNames: true)?.columns.first)
    }

    @Test func aColumnOfMySQLIsCutIntoClauses() throws {
        let read = try column(
            "`a,b` varchar(20) CHARACTER SET latin1 COLLATE latin1_bin NOT NULL DEFAULT 'x,)''y' COMMENT 'it''s NOT NULL, (or)' /*!80023 INVISIBLE */"
        )
        #expect(read.name == "a,b" && read.quotedName == "`a,b`" && read.type == "varchar(20)")
        #expect(read.clauses.map(\.text) == [
            "CHARACTER SET latin1", "COLLATE latin1_bin", "NOT NULL", "DEFAULT 'x,)''y'", "COMMENT 'it''s NOT NULL, (or)'",
            "/*!80023 INVISIBLE */",
        ])
        #expect(read.value(of: .collation) == "latin1_bin" && read.defaultValue == "'x,)''y'" && !read.isNullable)
        #expect(read.definition == "varchar(20) CHARACTER SET latin1 COLLATE latin1_bin NOT NULL DEFAULT 'x,)''y' "
            + "COMMENT 'it''s NOT NULL, (or)' /*!80023 INVISIBLE */")
    }

    @Test(arguments: [
        ("`a` int unsigned NOT NULL AUTO_INCREMENT", "int unsigned", ["NOT NULL", "AUTO_INCREMENT"]),
        ("`a` decimal(5,2) unsigned zerofill DEFAULT '001.50'", "decimal(5,2) unsigned zerofill", ["DEFAULT '001.50'"]),
        ("`a` enum('x','NOT NULL') DEFAULT NULL", "enum('x','NOT NULL')", ["DEFAULT NULL"]),
        (
            "`a` timestamp(3) NULL DEFAULT CURRENT_TIMESTAMP(3) ON UPDATE CURRENT_TIMESTAMP(3)", "timestamp(3)",
            ["NULL", "DEFAULT CURRENT_TIMESTAMP(3)", "ON UPDATE CURRENT_TIMESTAMP(3)"]
        ),
        (
            "`a` int GENERATED ALWAYS AS ((`b` + 1)) STORED NOT NULL", "int",
            ["GENERATED ALWAYS AS ((`b` + 1)) STORED", "NOT NULL"]
        ),
        ("`a` longtext DEFAULT NULL CHECK (json_valid(`a`))", "longtext", ["DEFAULT NULL", "CHECK (json_valid(`a`))"]),
        ("`a` int DEFAULT (1 + 2)", "int", ["DEFAULT (1 + 2)"]),
        ("`a` bit(3) DEFAULT b'101'", "bit(3)", ["DEFAULT b'101'"]),
        (
            #"`a` varchar(9) DEFAULT (concat(_utf8mb4'it\'s','\\')) COMMENT 'it''s'"#, "varchar(9)",
            [#"DEFAULT (concat(_utf8mb4'it\'s','\\'))"#, "COMMENT 'it''s'"]
        ),
        ("`a` point NOT NULL /*!80003 SRID 4326 */", "point", ["NOT NULL", "/*!80003 SRID 4326 */"]),
    ])
    func typesAndClauses(definition: String, type: String, clauses: [String]) throws {
        let read = try column(definition)
        #expect(read.type == type)
        #expect(read.clauses.map(\.text) == clauses)
    }

    /// As MySQL and MariaDB write a quote in a check. SQLite keeps what was
    /// typed, and a backslash means nothing there.
    @Test func aQuoteBehindABackslashDoesNotEndAString() {
        let sql = #"CREATE TABLE `t` (`a` int DEFAULT NULL, CONSTRAINT `c` CHECK (`a` <> 'it\'s, ('), `b` int DEFAULT NULL)"#
        #expect(CreateTableText(sql, quotesNames: true)?.columns.map(\.name) == ["a", "b"])
        #expect(CreateTableText(sql, quotesNames: false) == nil)
        let typed = #"CREATE TABLE t (a TEXT DEFAULT '\', b TEXT)"#
        #expect(CreateTableText(typed, quotesNames: false)?.columns.map(\.name) == ["a", "b"])
    }

    @Test func aGeneratedColumnTellsItsExpression() throws {
        let stored = try #require(try column("`a` int GENERATED ALWAYS AS ((`b` + 1)) STORED").generation)
        #expect(stored.expression == "((`b` + 1))" && stored.isStored)
        let virtual = try #require(try column("`a` int GENERATED ALWAYS AS (`b`) VIRTUAL").generation)
        #expect(virtual.expression == "(`b`)" && !virtual.isStored)
        #expect(try column("`a` int").generation == nil)
    }

    @Test func oneChangedPartLeavesTheRest() throws {
        var read = try column("`a` varchar(20) COLLATE utf8mb4_bin NOT NULL DEFAULT 'x' COMMENT 'c'")
        read.setNullable(true)
        #expect(read.definition == "varchar(20) COLLATE utf8mb4_bin NULL DEFAULT 'x' COMMENT 'c'")
        read.setDefault(nil)
        #expect(read.definition == "varchar(20) COLLATE utf8mb4_bin NULL COMMENT 'c'")
        read.setDefault("'y'")
        read.type = "text"
        read.setNullable(false)
        #expect(read.definition == "text COLLATE utf8mb4_bin NOT NULL DEFAULT 'y' COMMENT 'c'")
        read.removeCharacterSet()
        #expect(read.definition == "text NOT NULL DEFAULT 'y' COMMENT 'c'")
    }

    /// `DEFAULT NULL` and NOT NULL exclude each other.
    @Test func notNullTakesDefaultNullAway() throws {
        var read = try column("`a` int DEFAULT NULL COMMENT 'c'")
        read.setNullable(false)
        #expect(read.definition == "int NOT NULL COMMENT 'c'")
    }

    @Test func constraintsAndIndexesAreNoColumns() throws {
        let text = try #require(CreateTableText("""
        CREATE TABLE `t` (
          `id` int NOT NULL,
          PRIMARY KEY (`id`),
          UNIQUE KEY `u` (`id`,`id2`),
          CONSTRAINT `c` CHECK ((`id` > 0)),
          CONSTRAINT `f` FOREIGN KEY (`id`) REFERENCES `p` (`id`) ON DELETE SET NULL
        ) ENGINE=InnoDB
        """, quotesNames: true))
        #expect(text.columns.map(\.name) == ["id"])
        let others = text.items.compactMap { if case .other(let name, let keyword, _) = $0 { "\(keyword):\(name ?? "")" } else { nil } }
        #expect(others == ["PRIMARY:", "UNIQUE:", "CHECK:c", "FOREIGN:f"])
    }

    @Test(arguments: ["CREATE TABLE t AS SELECT (1)", "CREATE VIRTUAL TABLE t USING fts5(a, b)", "CREATE TABLE t (a int", "SELECT 1", ""])
    func whatIsNoListOfColumnsGivesNothing(sql: String) {
        #expect(CreateTableText(sql, quotesNames: false) == nil)
    }

    @Test func sqliteKeepsWhatWasTyped() throws {
        let text = try #require(CreateTableText("""
        CREATE TABLE "t" ( -- the first, (one
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          [a b] TEXT COLLATE NOCASE /* why */ NOT NULL ON CONFLICT IGNORE,
          bare,
          total REAL AS (a * 2) STORED,
          named TEXT CONSTRAINT short CHECK (length(named) < 9) REFERENCES p ON DELETE SET NULL,
          CONSTRAINT pair UNIQUE (bare, total)
        ) STRICT
        """, quotesNames: false))
        #expect(text.columns.map(\.name) == ["id", "a b", "bare", "total", "named"])
        #expect(text.columns.map(\.type) == ["INTEGER", "TEXT", "", "REAL", "TEXT"])
        #expect(text.columns[1].value(of: .collation) == "NOCASE" && !text.columns[1].isNullable)
        #expect(text.columns[3].generation?.expression == "(a * 2)" && text.columns[3].generation?.isStored == true)
        #expect(text.columns[4].clauses.map(\.text) == [
            "CONSTRAINT short", "CHECK (length(named) < 9)", "REFERENCES p", "ON DELETE SET NULL",
        ])
    }

    @Test func aCheckIsCutIntoItsConditionAndTheRest() {
        let read = TableCheck(name: "c", clause: "CHECK (((a > 0) AND (b <> ')'::text))) NO INHERIT NOT VALID")
        #expect(read == TableCheck(
            name: "c", condition: "((a > 0) AND (b <> ')'::text))", extras: ["NO INHERIT NOT VALID"]
        ))
        for clause in ["UNIQUE (a)", "CHECK", "CHECK ()", "CHECK ((a > 0)", ""] {
            #expect(TableCheck(name: "c", clause: clause) == nil)
        }
        let array = TableCheck(name: "c", clause: "CHECK ((a = ANY (ARRAY['x]'::text, ')'::text]))) NOT VALID", readsArrays: true)
        #expect(array?.condition == "(a = ANY (ARRAY['x]'::text, ')'::text]))" && array?.extras == ["NOT VALID"])
    }

    /// One that never looked at the rows before it is enforced for new ones.
    @Test func onlyACheckThatIsOffIsNotEnforced() {
        for (extras, isEnforced) in [
            ([], true), (["NO INHERIT NOT VALID"], true), (["WITH NOCHECK", "NOT FOR REPLICATION"], true),
            (["NO INHERIT NOT ENFORCED"], false), (["NOCHECK CONSTRAINT", "NOT FOR REPLICATION"], false),
        ] as [([String], Bool)] {
            #expect(TableCheck(name: nil, condition: "a > 0", extras: extras).isEnforced == isEnforced, "\(extras)")
        }
    }
}
