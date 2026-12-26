import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

@Suite("What a statement does to tables and views")
struct SchemaStatementTests {
    private typealias Action = SchemaStatement.Action

    private func read(_ sql: String, _ driver: DriverID) -> [String] {
        lines(SchemaStatement.changes(in: sql, driver: driver))
    }

    /// Each change as `target: action`, with a `?` when it is not certain.
    private func lines(_ changes: [SchemaStatement.Change]) -> [String] {
        changes.map { change in
            let target = switch change.target {
            case .object(let name): [name.catalog, name.schema, name.name].compactMap { $0 }.joined(separator: ".")
            case .schema(let name): "schema \(name)"
            case .unnamed(let schema): "in \(schema ?? "any")"
            case .anything: "anything"
            }
            if change.action == .unread { return "unread" }
            return "\(target): \(text(change.action))\(change.isCertain ? "" : "?")"
        }
    }

    private func text(_ action: Action) -> String {
        switch action {
        case .created: "created"
        case .temporaryCreated: "temporary"
        case .dropped: "dropped"
        case .redefined: "redefined"
        case .renamed(let new): "renamed to \([new.catalog, new.schema, new.name].compactMap { $0 }.joined(separator: "."))"
        case .columnAdded(let name): "column \(name) added"
        case .columnDropped(let name): "column \(name) dropped"
        case let .columnRenamed(old, new): "column \(old) renamed to \(new)"
        case let .columnAltered(name, change): "column \(name)" + text(change)
        case let .index(step, name): "index \(name ?? "-") \(step)"
        case .foreignKeyAdded(let columns): "key \(columns.joined(separator: "+")) added"
        case .foreignKeyDropped: "key dropped"
        case .foreignKeysChecked(let isChecked): isChecked ? "keys checked" : "keys not checked"
        case .primaryKeyAdded(let columns): "primary \(columns.joined(separator: "+")) added"
        case .primaryKeyDropped: "primary dropped"
        case let .constraint(step, name): "constraint \(name ?? "-") \(step)"
        case .droppedWithDependents: "dependents"
        case .unread: "unread"
        }
    }

    /// What is written, and in parentheses what can change besides.
    private func text(_ change: SchemaStatement.ColumnChange) -> String {
        var parts: [String] = []
        if let type = change.type { parts.append("type \(type)") }
        if let isNullable = change.isNullable { parts.append(isNullable ? "null" : "not null") }
        if let value = change.defaultValue { parts.append("default \(value.isEmpty ? "-" : value)") }
        if !change.open.isEmpty { parts.append("(\(change.open.map { "\($0)" }.sorted().joined(separator: "+")))") }
        return parts.map { " " + $0 }.joined()
    }

    @Test(arguments: [
        ("ALTER TABLE Shop.Orders ADD COLUMN Note text, DROP COLUMN \"Old\"", ["shop.orders: column note added", "shop.orders: column Old dropped"]),
        ("ALTER TABLE IF EXISTS ONLY orders ADD note numeric(10, 2) DEFAULT 0", ["orders: column note added?"]),
        ("ALTER TABLE orders ADD COLUMN IF NOT EXISTS note text", ["orders: column note added?"]),
        ("ALTER TABLE orders ADD COLUMN buyer int REFERENCES people (id)", ["orders: column buyer added", "orders: key buyer added"]),
        ("ALTER TABLE orders ADD CONSTRAINT k FOREIGN KEY (a, \"B\") REFERENCES other (x, y)", ["orders: key a+B added"]),
        ("ALTER TABLE orders ADD CONSTRAINT u UNIQUE (a)", ["orders: index u added", "orders: constraint u added"]),
        ("ALTER TABLE orders ADD PRIMARY KEY (a, b)", ["orders: index - added", "orders: primary a+b added"]),
        ("ALTER TABLE orders ADD CHECK (a > 0), ADD CONSTRAINT x EXCLUDE USING gist (a WITH &&)", [
            "orders: constraint - added", "orders: index x added", "orders: constraint x added",
        ]),
        ("ALTER TABLE orders ADD COLUMN a int CHECK (a > 0)", ["orders: column a added", "orders: constraint - added"]),
        ("ALTER TABLE orders VALIDATE CONSTRAINT k, ALTER CONSTRAINT f DEFERRABLE", [
            "orders: constraint k altered", "orders: constraint f altered",
        ]),
        ("ALTER TABLE orders DROP CONSTRAINT IF EXISTS k", ["orders: constraint k dropped?"]),
        ("ALTER TABLE orders DISABLE TRIGGER ALL, ENABLE TRIGGER ALL", ["orders: keys not checked", "orders: keys checked"]),
        ("ALTER TABLE orders ENABLE REPLICA TRIGGER ALL, ENABLE ALWAYS TRIGGER ALL", ["orders: keys not checked", "orders: keys checked"]),
        ("ALTER TABLE orders DISABLE TRIGGER \"RI_ConstraintTrigger_c_16401\"", ["orders: keys not checked"]),
        ("ALTER TABLE orders ALTER COLUMN a TYPE bigint, ALTER b SET NOT NULL, ALTER c DROP DEFAULT", [
            "orders: column a type bigint (defaultValue+rules)", "orders: column b not null", "orders: column c default -",
        ]),
        ("ALTER TABLE orders RENAME a TO b", ["orders: column a renamed to b"]),
        ("ALTER TABLE shop.orders RENAME TO bills", ["shop.orders: renamed to shop.bills", "shop.bills: created"]),
        ("ALTER TABLE shop.orders SET SCHEMA old", ["shop.orders: renamed to old.orders", "old.orders: created"]),
        ("CREATE UNIQUE INDEX CONCURRENTLY i ON shop.orders USING btree (a)", ["shop.orders: index i added"]),
        ("CREATE INDEX ON orders (a)", ["orders: index - added"]),
        ("DROP INDEX shop.i", ["in shop: index i dropped"]),
        ("CLUSTER shop.orders USING i", ["shop.orders: index - altered"]),
        ("CLUSTER (VERBOSE ON) orders USING i", ["orders: index - altered"]),
        ("CLUSTER VERBOSE i ON shop.orders", ["shop.orders: index - altered"]),
        ("ALTER TABLE orders CLUSTER ON i, SET WITHOUT CLUSTER", ["orders: index - altered", "orders: index - altered"]),
        ("ALTER TABLE orders REPLICA IDENTITY USING INDEX i", ["orders: index - altered"]),
        ("ALTER TABLE orders REPLICA IDENTITY FULL", ["orders: index - altered"]),
        ("ALTER INDEX shop.i SET (fillfactor = 50)", ["in shop: index i altered"]),
        ("ALTER INDEX IF EXISTS i RESET (fillfactor)", ["in any: index i altered?"]),
        ("ALTER INDEX i SET TABLESPACE fast", ["in any: index i altered"]),
        ("COMMENT ON INDEX shop.\"I\" IS 'x'", ["in shop: index I altered"]),
        ("ALTER INDEX shop.i RENAME TO j", ["in shop: index i dropped", "in shop: index j added"]),
        ("CREATE OR REPLACE VIEW v AS SELECT 1", ["v: redefined"]),
        ("CREATE MATERIALIZED VIEW v AS SELECT 1", ["v: created"]),
        ("DROP TABLE a, shop.b CASCADE", ["a: dropped", "shop.b: dropped", "in any: dependents?"]),
        ("DROP SCHEMA shop CASCADE", ["schema shop: dropped?", "in any: dependents?"]),
        ("CREATE TEMP TABLE t (id int)", ["t: temporary"]),
        ("SELECT * INTO copy FROM orders", ["copy: created"]),
        ("SELECT * INTO TEMP copy FROM orders", ["copy: temporary"]),
        ("CREATE FUNCTION f() RETURNS void LANGUAGE sql AS 'ALTER TABLE t ADD c int'", []),
        ("CREATE FUNCTION f() RETURNS int LANGUAGE sql AS 'SELECT 1'; ALTER TABLE t ADD c int", ["t: column c added"]),
        ("DO $$ BEGIN ALTER TABLE t ADD c int; END $$", ["unread"]),
        ("ALTER TABLE orders RENAME CONSTRAINT k TO l", [
            "orders: constraint k dropped", "orders: index k dropped", "orders: constraint l added", "orders: index l added",
        ]),
        ("ALTER TABLE orders DROP COLUMN a CASCADE", ["orders: column a dropped", "in any: dependents?"]),
        ("ALTER TABLE orders ADD CONSTRAINT k PRIMARY KEY USING INDEX i", [
            "orders: index i dropped", "orders: index k added", "orders: primary  added",
        ]),
        ("DROP SEQUENCE s CASCADE", ["in any: dependents?"]),
        ("ALTER TABLE orders ALTER a SET DEFAULT 'x y'::text, ALTER b DROP IDENTITY IF EXISTS", [
            "orders: column a default 'x y'::text", "orders: column b (defaultValue+rules)",
        ]),
        ("ALTER TABLE orders ALTER a SET SOMETHING NEW", ["unread"]),
        ("UPDATE t SET a = 'ALTER TABLE t ADD c int' -- DROP TABLE t", []),
        ("BEGIN; ALTER TABLE t ADD c int; COMMIT", ["t: column c added"]),
    ])
    func postgres(sql: String, changes: [String]) {
        #expect(read(sql, .postgres) == changes)
    }

    @Test(arguments: [
        ("ALTER TABLE `shop`.`Orders`\n  ADD COLUMN `Note` text AFTER `id`,\n  DROP INDEX `i`,\n  ADD UNIQUE INDEX `u` (`a`, `b`)", [
            "shop.Orders: column Note added", "shop.Orders: index i dropped", "shop.Orders: index u added",
            "shop.Orders: constraint u added",
        ]),
        ("ALTER TABLE orders ADD (a int, b varchar(3))", ["orders: column a added", "orders: column b added"]),
        ("ALTER TABLE orders CHANGE a b int, CHANGE c c bigint, MODIFY d text", [
            "orders: column a renamed to b", "orders: column b type int (defaultValue+nullable+rules)",
            "orders: column c type bigint (defaultValue+nullable+rules)", "orders: column d type text (defaultValue+nullable+rules)",
        ]),
        ("ALTER TABLE orders MODIFY a varchar(20) CHARACTER SET utf8mb4 NOT NULL DEFAULT 'x' COMMENT 'key'", [
            "orders: column a type varchar(20) not null default 'x' (defaultValue+nullable+rules)",
        ]),
        ("ALTER TABLE orders ALTER a SET INVISIBLE, ALTER INDEX i INVISIBLE", ["orders: column a (rules)"]),
        ("ALTER TABLE orders DROP PRIMARY KEY, ADD CONSTRAINT p PRIMARY KEY (a)", [
            "orders: index PRIMARY dropped", "orders: primary dropped", "orders: index PRIMARY added", "orders: primary a added",
        ]),
        ("CREATE UNIQUE INDEX u ON orders (a)", ["orders: index u added", "orders: constraint u added"]),
        ("ALTER TABLE orders CONVERT TO CHARACTER SET utf8mb4", ["unread"]),
        ("ALTER TABLE orders ENGINE=InnoDB DEFAULT CHARSET=utf8mb4", ["unread"]),
        ("CREATE DEFINER=user@localhost VIEW v AS SELECT 1", ["v: created"]),

        ("ALTER TABLE orders ADD CONSTRAINT k FOREIGN KEY fk (a) REFERENCES o (id), DROP FOREIGN KEY old", [
            "orders: key a added", "orders: key dropped",
        ]),
        ("ALTER TABLE orders RENAME INDEX i TO j, RENAME COLUMN a TO b", [
            "orders: index i dropped", "orders: index j added", "orders: constraint i dropped?", "orders: constraint j added?",
            "orders: column a renamed to b",
        ]),
        ("ALTER TABLE orders DROP CHECK k, ALTER CHECK c NOT ENFORCED", ["orders: constraint k dropped", "orders: constraint c altered"]),
        ("ALTER TABLE orders ADD a int, DROP CHECK k", ["orders: column a added", "orders: constraint k dropped"]),
        ("ALTER TABLE orders RENAME bills", ["orders: renamed to bills", "bills: created"]),
        ("RENAME TABLE a TO b, c TO shop.d", ["a: renamed to b", "b: created", "c: renamed to shop.d", "shop.d: created"]),
        ("CREATE DEFINER=`root`@`%` SQL SECURITY INVOKER VIEW v AS SELECT 1", ["v: created"]),
        ("ALTER ALGORITHM=MERGE VIEW v AS SELECT 2", ["v: redefined"]),
        ("DROP INDEX i ON orders", ["orders: index i dropped"]),
        ("CREATE TEMPORARY TABLE IF NOT EXISTS t (a int)", ["t: temporary?"]),
        ("ALTER TABLE t ADD c int /*!80000 INVISIBLE */", ["t: column c added?"]),
        ("CREATE TRIGGER g BEFORE INSERT ON t FOR EACH ROW SET NEW.a = 1", []),
    ])
    func mysql(sql: String, changes: [String]) {
        #expect(read(sql, .mysql) == changes)
    }

    @Test(arguments: [
        ("ALTER TABLE [dbo].[Orders] ADD [a] int, b nvarchar(20) NULL", ["dbo.Orders: column a added", "dbo.Orders: column b added"]),
        ("ALTER TABLE dbo.orders DROP COLUMN a, b", ["dbo.orders: column a dropped", "dbo.orders: column b dropped"]),
        ("ALTER TABLE dbo.orders DROP CONSTRAINT k, COLUMN a", ["dbo.orders: constraint k dropped", "dbo.orders: column a dropped"]),
        ("ALTER TABLE dbo.orders ALTER COLUMN a bigint NOT NULL", ["dbo.orders: column a type bigint not null (nullable+rules)"]),
        ("ALTER TABLE dbo.orders WITH NOCHECK ADD CONSTRAINT k FOREIGN KEY (a) REFERENCES dbo.o (id)", ["dbo.orders: key a added"]),
        ("ALTER TABLE dbo.orders WITH CHECK CHECK CONSTRAINT k", ["dbo.orders: constraint k altered"]),
        ("ALTER TABLE dbo.orders NOCHECK CONSTRAINT ALL", ["dbo.orders: constraint - altered"]),
        ("EXEC sp_rename N'[dbo].[orders].[a]', N'b', N'COLUMN'", ["dbo.orders: column a renamed to b"]),
        ("EXEC sp_rename N'dbo.orders.i', N'j', N'INDEX'", ["dbo.orders: index i dropped", "dbo.orders: index j added"]),
        ("EXEC sp_rename 'dbo.orders', 'bills'", [
            "dbo.orders: renamed to dbo.bills", "dbo.bills: created", "in dbo: constraint orders dropped?", "in dbo: index orders dropped?",
            "in dbo: constraint bills added?", "in dbo: index bills added?",
        ]),
        ("EXEC tidy_up 'dbo.orders', 'bills'", ["unread"]),
        ("EXEC sp_rename @path, N'b', N'COLUMN'", ["unread"]),
        ("DECLARE @s nvarchar(99) = N'ALTER TABLE t ADD c int' EXEC (@s)", ["unread"]),
        ("ALTER TABLE dbo.orders ADD CONSTRAINT d DEFAULT ((0)) FOR a", ["dbo.orders: column a default ((0))"]),
        ("ALTER TABLE dbo.orders ALTER COLUMN a ADD PERSISTED", ["dbo.orders: column a (rules)"]),
        ("ALTER INDEX i ON dbo.orders SET (IGNORE_DUP_KEY = ON)", ["dbo.orders: index i altered"]),
        ("ALTER INDEX ALL ON dbo.orders REBUILD WITH (FILLFACTOR = 80, ONLINE = ON)", ["dbo.orders: index - altered"]),
        ("ALTER TABLE dbo.orders REBUILD PARTITION = ALL WITH (DATA_COMPRESSION = PAGE)", ["dbo.orders: index - altered"]),
        ("DROP INDEX orders.i", ["orders: index i dropped"]),
        ("DROP INDEX i ON dbo.orders", ["dbo.orders: index i dropped"]),
        ("CREATE OR ALTER VIEW dbo.v AS SELECT 1 AS a", ["dbo.v: redefined"]),
        ("IF NOT EXISTS (SELECT 1 FROM x) ALTER TABLE dbo.t ADD c int", ["dbo.t: column c added?"]),
        ("CREATE PROCEDURE p AS ALTER TABLE dbo.t ADD c int", []),
        // As the history has a batch that ran three times.
        ("ALTER TABLE dbo.t ALTER COLUMN a varchar(20) NULL\nGO 3", ["dbo.t: column a type varchar(20) null (nullable+rules)"]),
    ])
    func sqlServer(sql: String, changes: [String]) {
        #expect(read(sql, .sqlserver) == changes)
    }

    @Test(arguments: [
        ("ALTER TABLE \"orders\" ADD COLUMN \"note\" TEXT", ["orders: column note added"]),
        ("CREATE INDEX main.i ON orders (a)", ["main.orders: index i added"]),
        ("DROP INDEX IF EXISTS i", ["in any: index i dropped?"]),
        ("CREATE TABLE IF NOT EXISTS t (id INTEGER)", ["t: created?"]),
    ])
    func sqlite(sql: String, changes: [String]) {
        #expect(read(sql, .sqlite) == changes)
    }

    /// A change made in the table designer can only be found again when each
    /// form its statements take is understood.
    @Test(arguments: [DriverID.postgres, .mysql, .sqlserver, .sqlite])
    func theStatementsOfTheTableDesignerAreUnderstood(driver: DriverID) throws {
        let original = TableDesign(
            name: "orders",
            columns: [ColumnDesign(name: "id", type: "int"), ColumnDesign(name: "buyer", type: "int"), ColumnDesign(name: "old", type: "int")],
            indexes: [IndexDesign(name: "by_id", columns: ["id"])]
        )
        var edited = original
        edited.columns[1].name = "it's"
        edited.columns[2] = ColumnDesign(name: "note", type: "int")
        edited.indexes = [IndexDesign(name: "by_note", columns: ["note"])]
        let dialect: any SQLDialect = switch driver {
        case .postgres: PostgresDialect()
        case .mysql: MySQLDialect()
        case .sqlserver: SQLServerDialect()
        default: SQLiteDialect()
        }
        let statements = try TableAlteration(original: original, edited: edited, driver: driver).statements(dialect: dialect)
        let changes = statements.flatMap { read($0, driver) }
        #expect(!changes.contains("unread"), "\(statements)")
        let renamed = "orders: column buyer renamed to it's"
        for expected in [renamed, "orders: column old dropped", "orders: column note added", "orders: index by_note added"] {
            #expect(changes.contains(expected), "\(expected): \(changes)")
        }
    }

    /// Only what cannot change a definition is passed over in silence, since
    /// "not found" is said of a period in which nothing else ran.
    @Test(arguments: [
        (DriverID.postgres, [
            "SELECT 1", "(SELECT 1) UNION SELECT 2", "WITH a AS (SELECT 1) INSERT INTO t SELECT * FROM a", "TRUNCATE t", "VACUUM FULL t",
            "REINDEX TABLE t", "COMMENT ON COLUMN t.a IS 'x'", "GRANT CREATE, ALTER SYSTEM ON t TO ada", "SET search_path = a", "ANALYZE",
            "EXPLAIN ANALYZE SELECT 1", "EXECUTE prepared (1)", "REFRESH MATERIALIZED VIEW v", "CREATE SEQUENCE s", "DROP SEQUENCE s",
            "CREATE TYPE mood AS ENUM ('a')", "ALTER TYPE mood ADD VALUE 'b'", "ALTER SEQUENCE s RESTART", "CREATE ROLE ada",
            "ALTER DEFAULT PRIVILEGES GRANT SELECT ON TABLES TO ada", "CREATE SCHEMA s", "CREATE PUBLICATION p FOR TABLE t",
            "ALTER PUBLICATION p ADD TABLE t", "CREATE POLICY p ON t USING (true)", "CLUSTER", "CLUSTER VERBOSE", "CLUSTER (VERBOSE ON) t",
            "ALTER TABLE t OWNER TO ada, ENABLE ROW LEVEL SECURITY, SET (fillfactor = 50), SET WITHOUT OIDS, NO FORCE ROW LEVEL SECURITY",
            "DROP FUNCTION f(int)", "CREATE TRIGGER g AFTER INSERT ON t EXECUTE FUNCTION f()",
            "ALTER TABLE t DISABLE TRIGGER USER, ENABLE TRIGGER g, ENABLE ALWAYS TRIGGER h, DISABLE TRIGGER \"ALL\", DISABLE RULE r",
        ]),
        (.mysql, [
            "REPLACE INTO t VALUES (1)", "SHOW CREATE TABLE t", "DO SLEEP(1)", "OPTIMIZE TABLE t", "LOAD DATA INFILE 'x' INTO TABLE t",
            "ALTER TABLE t AUTO_INCREMENT = 5, ROW_FORMAT = DYNAMIC, COMMENT = 'x', ALGORITHM = INPLACE, LOCK = NONE",
            "ALTER TABLE t ADD PARTITION (PARTITION p VALUES LESS THAN (5)), DROP PARTITION q", "CREATE DATABASE other",
            "RENAME USER a TO b", "DROP TEMPORARY TABLE t",
            "CREATE PROCEDURE p() BEGIN ALTER TABLE t ADD c int; END",
        ]),
        (.sqlserver, [
            "DBCC CHECKDB", "EXEC sp_help 'dbo.t'", "PRINT 'x'", "DECLARE @a int = 1", "UPDATE STATISTICS dbo.t", "SELECT 1 INTO #t",
            "ALTER TABLE dbo.t REBUILD", "ALTER INDEX i ON dbo.t REORGANIZE", "ALTER INDEX ALL ON dbo.t REBUILD", "ALTER TABLE dbo.t SET (LOCK_ESCALATION = AUTO)",
            "ALTER TABLE dbo.t DISABLE TRIGGER ALL", "ALTER TABLE dbo.t ALTER COLUMN a ADD SPARSE", "CREATE SYNONYM s FOR dbo.t", "CREATE USER ada", "DISABLE TRIGGER g ON dbo.t",
        ]),
        (.sqlite, ["PRAGMA foreign_keys = ON", "ATTACH 'a.db' AS a", "REINDEX", "SAVEPOINT s"]),
    ])
    func whatLeavesTheSchemaAlone(driver: DriverID, statements: [String]) {
        for sql in statements {
            let names = read(sql, driver).filter { $0 != "#t: created" }
            #expect(names.isEmpty, "\(sql): \(names)")
        }
    }

    @Test(arguments: [
        (DriverID.postgres, [
            "CALL p()", "CREATE EXTENSION postgis", "DROP EXTENSION postgis", "DROP OWNED BY ada", "IMPORT FOREIGN SCHEMA a FROM SERVER s INTO b",
            "ALTER TYPE mood RENAME TO state", "ALTER TYPE mood RENAME VALUE 'a' TO 'b'", "ALTER SEQUENCE s RENAME TO r",
            "ALTER FUNCTION f() RENAME TO g", "ALTER SCHEMA s RENAME TO r", "ALTER DOMAIN d SET NOT NULL", "DROP DATABASE shop",
            "ALTER TABLE t ATTACH PARTITION p DEFAULT", "ALTER TABLE t INHERIT p", "ALTER INDEX i ATTACH PARTITION j",
            "REINDEX (TABLESPACE fast) TABLE t",
            "COMMIT PREPARED 'a'", "EXPLAIN ANALYZE CREATE TABLE t AS SELECT 1", "CREATE RULE r AS ON SELECT TO t DO INSTEAD SELECT 1", "SOMETHING NEW",
        ]),
        (.mysql, ["CALL p()", "EXECUTE s", "IMPORT TABLE FROM 'x'", "BEGIN NOT ATOMIC ALTER TABLE t ADD c int; END", "ALTER TABLE t ENGINE = MEMORY", "ALTER TABLE t DEFAULT CHARSET latin1"]),
        (.sqlserver, [
            "BULK INSERT dbo.t FROM 'x'", "ALTER INDEX i ON dbo.t DISABLE", "ALTER SCHEMA a TRANSFER dbo.t", "EXEC sp_bindefault 'd', 't.a'",
            "ALTER TABLE dbo.t SET (SYSTEM_VERSIONING = ON)", "RESTORE DATABASE shop FROM DISK = 'x'", "sp_rename 'a', 'b'",
        ]),
        (.sqlite, ["PRAGMA writable_schema = ON"]),
    ])
    func whatIsNotUnderstoodSaysSo(driver: DriverID, statements: [String]) {
        for sql in statements { #expect(read(sql, driver).contains("unread"), "\(sql): \(read(sql, driver))") }
    }

    /// A server undoes one statement that fails, but not the ones before it,
    /// and some work in steps.
    @Test(arguments: [
        (DriverID.postgres, "ALTER TABLE t ADD c int", []),
        (.postgres, "CREATE INDEX i ON t (a)", []),
        (.postgres, "CREATE INDEX CONCURRENTLY i ON t (a)", ["t: index i added"]),
        (.postgres, "REINDEX TABLE CONCURRENTLY t", ["unread"]),
        (.postgres, "ALTER TABLE t ADD c int; COMMIT; SELECT 1 / 0", ["t: column c added"]),
        (.postgres, "CALL p()", ["unread"]),
        (.postgres, "CREATE EXTENSION postgis", []),
        (.postgres, "SELCT 1", []),
        (.mysql, "DROP TABLE a", []),
        (.mysql, "DROP TABLE a, b", ["a: dropped", "b: dropped"]),
        (.mysql, "DROP DATABASE shop", ["schema shop: dropped?"]),
        (.mysql, "ALTER TABLE t ADD c int, DROP COLUMN d", []),
        (.sqlserver, "ALTER TABLE t ADD c int", []),
        (.sqlserver, "DECLARE @a int = 1 ALTER TABLE t ADD c int ALTER TABLE t ADD c int", ["t: column c added", "t: column c added"]),
        (.sqlserver, "EXEC tidy_up", ["unread"]),
        (.sqlserver, "EXEC sp_rename 't.a', 'b', 'COLUMN'", []),
        (.sqlserver, "SELECT a INTO copy FROM t", ["copy: created"]),
        (.sqlserver, "WITH s AS (SELECT a FROM t) SELECT a INTO copy FROM s", ["copy: created"]),
        (.sqlserver, "SELECT a FROM t", []),
        (.postgres, "SELECT a INTO copy FROM t", []),
        (.sqlite, "ALTER TABLE t ADD c int; ALTER TABLE t ADD c int", ["t: column c added", "t: column c added"]),
    ] as [(DriverID, String, [String])])
    func aTextThatFailedCanHaveDoneAPart(driver: DriverID, sql: String, left: [String]) {
        #expect(lines(SchemaStatement.changes(leftByFailed: sql, driver: driver)) == left)
    }

    @Test func typesAndValuesAreComparedByMeaning() {
        #expect(DefinitionText.isSameType("VARCHAR ( 20 )", "character varying(20)"))
        #expect(DefinitionText.isSameType("timestamptz(3)", "timestamp(3) with time zone"))
        #expect(DefinitionText.isSameType("int[]", "integer[]"))
        #expect(DefinitionText.isSameType("[nvarchar](20)", "nvarchar(20)"))
        #expect(!DefinitionText.isSameType("varchar(10)", "character varying(20)"))
        #expect(!DefinitionText.isSameType("enum('A')", "enum('a')"))
        #expect(DefinitionText.isSameValue("'new'", "'new'::text") && DefinitionText.isSameValue("0", "((0))"))
        #expect(DefinitionText.isSameValue("NOW()", "now()") && DefinitionText.isSameValue("N'it''s'", "('it''s')"))
        #expect(!DefinitionText.isSameValue("'New'", "'new'") && !DefinitionText.isSameValue("(1)+(2)", "1)+(2"))
        #expect(DefinitionText.isNoValue("NULL") && !DefinitionText.isNoValue("'NULL'"))
    }

    @Test func otherEnginesHaveNone() {
        #expect(read("ALTER TABLE t ADD c int", .mongodb).isEmpty)
        #expect(SchemaStatement.leadsWithChange("-- first\n  alter table t add c int"))
        #expect(!SchemaStatement.leadsWithChange("SELECT 1; ALTER TABLE t ADD c int"))
    }
}

/// What the history is told of the transaction a statement ran in.
@Suite("Transaction of a statement in the history")
struct StatementTransactionTests {
    private func makeSession(
        _ connection: RecordedConnection, _ driver: DriverID, dialect: any SQLDialect = PostgresDialect()
    ) -> Session {
        Session(
            id: UUID(), profileID: UUID(), isProduction: false, config: ConnectionConfig(driver: driver, name: "recorded", database: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: dialect,
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: true
        )
    }

    @Test func aStatementIsSavedOnceItsTransactionIs() async throws {
        let session = makeSession(RecordedConnection(matching: .contains), .postgres)
        func run(_ sql: String) async throws { for try await _ in QueryService.execute(sql, on: session, autoLimit: nil) {} }
        let ends = RecordedHistory.Ends(of: session)
        let recorded = try await RecordedHistory.statements(of: session, ends: ends) {
            ends.clear()
            for sql in [
                "ALTER TABLE t ADD a int", "BEGIN", "ALTER TABLE t ADD b int", "COMMIT", "BEGIN", "ALTER TABLE t ADD c int", "ROLLBACK",
                "BEGIN", "SAVEPOINT s", "ALTER TABLE t ADD d int", "ROLLBACK TO s", "ALTER TABLE t ADD e int", "COMMIT",
            ] { try await run(sql) }
        }
        // ROLLBACK TO leaves the transaction open for what follows it.
        #expect(ends.all == [true, false, false, true])
        #expect(recorded.filter { $0.sql.hasPrefix("ALTER") }.map(\.transaction) == [.saved, .open, .open, .open, .open])
        #expect(recorded.allSatisfy { $0.sessionID == session.id })
    }

    /// What stands behind a ROLLBACK in one text is not undone by it.
    @Test func aTextThatUndoesAndChangesSaysNeither() async throws {
        let session = makeSession(RecordedConnection(matching: .contains), .postgres)
        let recorded = try await RecordedHistory.statements(of: session) {
            for sql in ["BEGIN", "ROLLBACK; ALTER TABLE t ADD a int", "BEGIN", "ROLLBACK; SELECT 2"] {
                for try await _ in QueryService.execute(sql, on: session, autoLimit: nil) {}
            }
        }
        #expect(recorded.map(\.transaction) == [.open, nil, .open, .undone])
    }

    /// The COMMIT can have gone through. What the connection says of its
    /// transaction afterwards does not tell.
    @Test(arguments: [("COMMIT", ServerTransactionState.none), ("COMMIT; BEGIN", .open)])
    func aCommitWithoutAnAnswerSettlesNothing(end: String, state: ServerTransactionState) async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .fails("COMMIT", with: DriverError.writeOutcomeUnknown),
        ])
        let session = makeSession(connection, .libsql)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let ends = RecordedHistory.Ends(of: session)
        let recorded = try await RecordedHistory.statements(of: session, ends: ends) {
            ends.clear()
            await connection.reportServerTransactionState(.open)
            for sql in ["BEGIN", "ALTER TABLE t ADD a int"] {
                for try await _ in QueryService.execute(sql, on: session, autoLimit: nil) {}
            }
            await connection.reportServerTransactionState(state)
            await #expect(throws: DriverError.self) {
                for try await _ in QueryService.execute(end, on: session, autoLimit: nil) {}
            }
        }
        let expected: [Bool?] = [nil]
        #expect(ends.all == expected)
        #expect(recorded.map(\.status) == [.success, .success, .unconfirmed])
        #expect(recorded.map(\.transaction) == [.open, .open, nil])
    }

    /// What ends a transaction, and whether that saved it. A stopped COMMIT
    /// can have gone through, MySQL commits before DDL that then fails, and so
    /// does a text whose COMMIT stands before what fails. An UPDATE that fails
    /// in a deadlock undoes it, and a COMMIT that is refused does too.
    private static let endings: [(DriverID, String, DriverError, Bool?)] = [
        (.postgres, "COMMIT", .cancelled, nil),
        (.mysql, "ALTER TABLE t ADD a int", .queryFailed(message: "Duplicate column name 'a'", code: 1060), nil),
        (.mysql, "UPDATE t SET a = 1", .queryFailed(message: "Deadlock found", code: 1213), false),
        (.sqlserver, "COMMIT; SELECT 1/0", .queryFailed(message: "Divide by zero", code: 8134), nil),
        (.sqlserver, "COMMIT SELECT 1/0", .queryFailed(message: "Divide by zero", code: 8134), nil),
        (.sqlserver, "INSERT INTO t VALUES (2); SELECT 1/0", .queryFailed(message: "Divide by zero", code: 8134), false),
        (.postgres, "COMMIT", .queryFailed(message: "duplicate key value", code: nil), false),
    ]

    @Test(arguments: endings)
    func aTransactionIsUndoneOnlyWhereThatIsKnown(
        driver: DriverID, last: String, error: DriverError, isSaved: Bool?
    ) async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.fails(last, with: error)])
        let dialect: any SQLDialect = driver == .mysql ? MySQLDialect() : PostgresDialect()
        let session = makeSession(connection, driver, dialect: dialect)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let ends = RecordedHistory.Ends(of: session)
        _ = try await RecordedHistory.statements(of: session, ends: ends) {
            ends.clear()
            await connection.reportServerTransactionState(.open)
            for sql in ["START TRANSACTION", "INSERT INTO t VALUES (1)"] {
                for try await _ in QueryService.execute(sql, on: session, autoLimit: nil) {}
            }
            await connection.reportServerTransactionState(.none)
            await #expect(throws: DriverError.self) {
                for try await _ in QueryService.execute(last, on: session, autoLimit: nil) {}
            }
        }
        #expect(ends.all == [isSaved])
    }

    /// A transaction that is open afterwards is the same one, unless the
    /// server or the text itself opens the next.
    private static let nextTransactions: [(DriverID, String, String, DriverError, [Bool?])] = [
        (.mysql, "SET autocommit = 0", "ALTER TABLE t ADD a int", .queryFailed(message: "Duplicate column name 'a'", code: 1060), [nil]),
        (.mysql, "SET autocommit = 0", "COMMIT", .cancelled, [nil]),
        (.mysql, "SET autocommit = 0", "UPDATE t SET a = 1", .queryFailed(message: "Unknown column 'a'", code: 1054), []),
        (.postgres, "BEGIN", "COMMIT AND CHAIN", .cancelled, [nil]),
        (.postgres, "BEGIN", "COMMIT; BEGIN", .cancelled, [nil]),
        (.postgres, "BEGIN", "ALTER TABLE t ADD a int", .cancelled, []),
    ]

    @Test(arguments: nextTransactions)
    func anOpenTransactionCanBeTheNextOne(
        driver: DriverID, begin: String, last: String, error: DriverError, expected: [Bool?]
    ) async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.fails(last, with: error)])
        let dialect: any SQLDialect = driver == .mysql ? MySQLDialect() : PostgresDialect()
        let session = makeSession(connection, driver, dialect: dialect)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let ends = RecordedHistory.Ends(of: session)
        _ = try await RecordedHistory.statements(of: session, ends: ends) {
            ends.clear()
            await connection.reportServerTransactionState(.open)
            for sql in [begin, "INSERT INTO t VALUES (1)"] {
                for try await _ in QueryService.execute(sql, on: session, autoLimit: nil) {}
            }
            await #expect(throws: DriverError.self) {
                for try await _ in QueryService.execute(last, on: session, autoLimit: nil) {}
            }
        }
        #expect(ends.all == expected)
    }

    /// The server can go on with a statement whose connection is gone, which
    /// one that it refused cannot.
    @Test func aStatementThatLostItsConnectionHasNoKnownEnd() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .fails("ADD a", with: DriverError.connectionLost("closed")), .fails("ADD b"),
        ])
        let session = makeSession(connection, .postgres)
        let recorded = try await RecordedHistory.statements(of: session) {
            for sql in ["ALTER TABLE t ADD a int", "ALTER TABLE t ADD b int"] {
                await #expect(throws: DriverError.self) {
                    for try await _ in QueryService.execute(sql, on: session, autoLimit: nil) {}
                }
            }
        }
        #expect(recorded.map(\.status) == [.failed, .failed])
        #expect(recorded.map(\.transaction) == [.open, nil])
    }
}

private let statementTransactionServers: [TestServer] = TestServer.postgresFamily + TestServer.mysqlFamily + TestServer.sqlServerFamily

/// A schema change in a transaction that is rolled back: PostgreSQL and SQL
/// Server undo it, and MySQL and MariaDB have saved it by then
/// (https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html).
/// Serialized: FreeTDS DB-Library's message handlers are process-global.
@Suite("Transaction of a schema change on servers", .serialized, .enabled(if: !statementTransactionServers.isEmpty))
struct StatementTransactionServerTests {
    @Test(arguments: statementTransactionServers)
    func aRolledBackChangeIsNotSaved(server: TestServer) async throws {
        let isMySQL = TestServer.mysqlFamily.contains { $0.label == server.label }
        let isSQLServer = TestServer.sqlServerFamily.contains { $0.label == server.label }
        let driver: DriverID = isMySQL ? .mysql : isSQLServer ? .sqlserver : .postgres
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        DriverRegistry.register(PostgresDriver.self)
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig(
            driver: driver, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: isSQLServer ? "master" : server.database
        ), profileID: UUID())
        let table = "bd_origin_\(UUID().uuidString.prefix(8).lowercased())"
        func run(_ sql: String) async throws { for try await _ in QueryService.execute(sql, on: session, autoLimit: nil) {} }
        let ends = RecordedHistory.Ends(of: session)
        do {
            let recorded = try await RecordedHistory.statements(of: session, ends: ends) {
                ends.clear()
                try await run(isMySQL ? "START TRANSACTION" : isSQLServer ? "BEGIN TRANSACTION" : "BEGIN")
                try await run("CREATE TABLE \(table) (id int)")
                try await run("ROLLBACK")
                if isMySQL { try await run("DROP TABLE \(table)") }
                try await run("CREATE TABLE \(table) (id int)")
                try await run("DROP TABLE \(table)")
            }
            let created = recorded.filter { $0.sql.hasPrefix("CREATE") }.map(\.transaction)
            #expect(created == [isMySQL ? .saved : .open, .saved])
            #expect(ends.all.contains(false))
            #expect(isMySQL || !ends.all.contains(true))
            if isMySQL {
                // With autocommit off the server counts a transaction as open
                // at all times, and saves a schema change all the same.
                let withoutAutocommit = try await RecordedHistory.statements(of: session, ends: ends) {
                    ends.clear()
                    try await run("SET autocommit = 0")
                    try await run("CREATE TABLE \(table) (id int)")
                    try await run("INSERT INTO \(table) VALUES (1)")
                    try await run("ROLLBACK")
                    try await run("DROP TABLE \(table)")
                    try await run("SET autocommit = 1")
                }
                let states = withoutAutocommit.filter { !$0.sql.hasPrefix("SET") && $0.sql != "ROLLBACK" }.map(\.transaction)
                #expect(states == [.saved, .open, .saved])
            }
        } catch {
            _ = try? await run("DROP TABLE \(table)")
            await manager.close(session.id)
            throw error
        }
        await manager.close(session.id)
    }
}
