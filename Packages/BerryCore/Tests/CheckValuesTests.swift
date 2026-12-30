import BerryDriverKit
import BerryDriverMySQL
import BerryDriverPostgres
import BerryDriverSQLite
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Synchronization
import Testing

@testable import BerryCore

/// The texts are what the servers named in `CheckValues` gave back.
@Suite("Values of a check constraint")
struct CheckValuesTests {
    @Test(arguments: [
        (.postgres, "CHECK ((a = ANY (ARRAY['new'::text, 'open'::text])))"),
        (.postgres, "CHECK (((a)::text = ANY ((ARRAY['new'::character varying, 'open'::character varying])::text[])))"),
        (.postgres, "CHECK (((a)::text = ANY (ARRAY['new'::text, 'open'::text])))"),
        (.postgres, "CHECK ((a = ANY (ARRAY['new'::bpchar, 'open'::bpchar])))"),
        (.postgres, "CHECK ((((a)::text = 'new'::text) OR ((a)::text = 'open'::text)))"),
        (.postgres, "CHECK (((a IS NULL) OR (a = ANY (ARRAY['new'::text, 'open'::text]))))"),
        (.postgres, "CHECK ((a = ANY (ARRAY['new'::text, 'open'::text]))) NOT VALID"),
        (.postgres, "CHECK ((a = ANY (ARRAY['new'::text, 'open'::text]))) NO INHERIT"),
        (.mysql, "(`a` in (_utf8mb4'new',_utf8mb4'open'))"), (.mysql, "((`a` is null) or (`a` in (_utf8mb4'new',_utf8mb4'open')))"),
        (.mysql, "`a` in ('new','open')"), (.mysql, "`a` = 'new' or 'open' = `a`"),
        (.sqlserver, "([a]='open' OR [a]='new')"), (.sqlserver, "([a]=N'open' OR [a]='new')"),
        (.sqlserver, "([a] IS NULL OR ([a]='open' OR [a]='new'))"),
        (.sqlite, "CHECK (a IN ('new', 'open'))"), (.sqlite, "CHECK (\"a\" == 'new' or [a]='open')"),
        (.libsql, "CHECK (a IN ('new' /* first */, 'open') -- all\n)"),
    ] as [(DriverID, String)])
    func fourServersGiveTheSameValues(driver: DriverID, text: String) {
        #expect(CheckValues.values(of: text, column: "a", driver: driver) == ["new", "open"])
        #expect(CheckValues.values(of: text, column: "b", driver: driver) == nil)
    }

    @Test(arguments: [
        (.postgres, "CHECK ((n = ANY (ARRAY[1, 2, '-3'::integer])))"), (.postgres, "CHECK ((n = ANY (ARRAY[(1)::bigint, (2)::bigint, '-3'::bigint])))"),
        (.postgres, "CHECK ((n = ANY (ARRAY[(1)::numeric, (2)::numeric, '-3'::numeric])))"), (.mysql, "(`n` in (1,2,-(3)))"),
        (.mysql, "`n` in (1,2,-3)"), (.sqlserver, "([n]=(-3) OR [n]=(2) OR [n]=(1))"), (.sqlite, "CHECK(n in (1, 2, -3))"),
    ] as [(DriverID, String)])
    func numbersAreReadWithTheirSign(driver: DriverID, text: String) {
        #expect(CheckValues.values(of: text, column: "n", driver: driver) == ["1", "2", "-3"])
    }

    @Test(arguments: [
        (.postgres, "CHECK (((a = 'x'::text) OR (e = 'y'::text)))"), (.postgres, "CHECK (((a = e) OR (a = 'y'::text)))"),
        (.mysql, "((`a` = _utf8mb4'x') or (`e` = _utf8mb4'y'))"), (.mysql, "`a` in (`e`,'y')"), (.sqlserver, "([a]='y' OR [a]=[e])"),
        (.sqlite, "CHECK (a = 'x' OR e = 'y')"),
    ] as [(DriverID, String)])
    func aCheckOnTwoColumnsGivesNothing(driver: DriverID, text: String) {
        for column in ["a", "e"] { #expect(CheckValues.values(of: text, column: column, driver: driver) == nil) }
    }

    /// And everything else that is no list of values.
    @Test(arguments: [
        (.postgres, "CHECK (((a >= 1) AND (a <= 3)))"), (.mysql, "(`a` between 1 and 3)"), (.sqlserver, "([a]>=(1) AND [a]<=(3))"),
        (.postgres, "CHECK ((a <> ALL (ARRAY['x'::text, 'y'::text])))"), (.mysql, "(`a` not in (_utf8mb4'x',_utf8mb4'y'))"),
        (.sqlserver, "(NOT ([a]='y' OR [a]='x'))"), (.postgres, "CHECK ((lower(a) = ANY (ARRAY['x'::text, 'y'::text])))"),
        (.postgres, "CHECK (((a COLLATE \"C\") = ANY (ARRAY['x'::text, 'y'::text])))"), (.sqlserver, "(([a]) collate Latin1_General_BIN='y')"),
        (.postgres, "CHECK (((a = ANY (ARRAY['x'::text, 'y'::text])) AND (length(a) < 5)))"),
        // These casts cut the value, or the column.
        (.postgres, "CHECK ((a = ANY (ARRAY[('xy'::character varying(1))::text, 'y'::text])))"),
        (.postgres, "CHECK ((((a)::character varying(2))::text = 'xy'::text))"), (.postgres, "CHECK (((a)::numeric = ANY (ARRAY[(1)::numeric, 2.5])))"),
        (.postgres, "CHECK ((a = ANY ('{x,y}'::text[])))"), (.mysql, "(`a` in (0x41,_utf8mb4'b'))"), (.mysql, "(`a` in (_latin1'x',_latin1'?'))"),
        (.sqlite, "CHECK (a IN (\"x\", 'y'))"), (.sqlite, "CHECK (a IN (007, 2.50))"), (.sqlite, "CHECK (a IN ('x') COLLATE NOCASE)"),
        // Nothing is refused here.
        (.postgres, "CHECK ((a = ANY (ARRAY['x'::text, 'y'::text]))) NOT ENFORCED"),
        (.sqlite, "CHECK (a IN ('x'"), (.sqlite, "CHECK (a IS NULL)"), (.sqlite, ""), (.redis, "a IN ('x')"),
    ] as [(DriverID, String)])
    func aRangeGivesNothing(driver: DriverID, text: String) {
        #expect(CheckValues.values(of: text, column: "a", driver: driver) == nil)
    }

    /// Compared with NULL no value is refused, so such a list lists nothing.
    @Test(arguments: [
        (.postgres, "CHECK ((a = ANY (ARRAY['new'::text, NULL::text])))"), (.mysql, "(`a` in (_utf8mb4'new',NULL))"),
        (.sqlserver, "([a]=NULL OR [a]='new')"), (.sqlite, "CHECK (a IN ('new', NULL))"),
    ] as [(DriverID, String)])
    func aListWithNullTakesEveryValue(driver: DriverID, text: String) {
        #expect(CheckValues.values(of: text, column: "a", driver: driver) == nil)
    }

    @Test func quotesInsideAValue() {
        func values(_ text: String, _ driver: DriverID) -> [String]? { CheckValues.values(of: text, column: "a", driver: driver) }
        let expected = [#"it's "x""#, #"back\slash"#]
        #expect(values(#"CHECK ((a = ANY (ARRAY['it''s "x"'::text, 'back\slash'::text])))"#, .postgres) == expected)
        #expect(values(#"(`a` in (_utf8mb4'it\'s "x"',_utf8mb4'back\\slash'))"#, .mysql) == expected)
        #expect(values(#"`a` in ('it\'s "x"','back\\slash')"#, .mysql) == expected)
        #expect(values(#"([a]='back\slash' OR [a]='it''s "x"')"#, .sqlserver) == expected)
        #expect(values(#"CHECK (a IN ('it''s "x"', 'back\slash'))"#, .sqlite) == expected)
        #expect(values(#"`a` in ('line\nbreak','tab\tx','é','100\\%')"#, .mysql) == ["line\nbreak", "tab\tx", "é", #"100\%"#])
        #expect(values("CHECK ((a = ANY (ARRAY['a]b'::text, '[c'::text, ''::text, ')'::text])))", .postgres) == ["a]b", "[c", "", ")"])
        // The server joins the two lines.
        for end in ["\n", "\r\n", "\r"] { #expect(values("([a]='x\\\(end)y' OR [a]='z')", .sqlserver) == nil) }
        #expect(values("([a]='x\ny')", .sqlserver) == ["x\ny"])
        // By a setting of the session it is one backslash or two.
        #expect(values(#"CHECK ((a = 'a\\b'::text))"#, .postgres) == nil)
    }

    @Test func aColumnIsFoundByItsName() {
        #expect(CheckValues.values(of: "([Odd ]] Name]='x')", column: "Odd ] Name", driver: .sqlserver) == ["x"])
        #expect(CheckValues.values(of: "(`Odd ``Name` = _utf8mb4'x')", column: "Odd `Name", driver: .mysql) == ["x"])
        for driver in [DriverID.mysql, .sqlserver, .sqlite] {
            #expect(CheckValues.values(of: "a = 'x'", column: "A", driver: driver) == ["x"])
        }
        #expect(CheckValues.values(of: "CHECK ((a = 'x'::text))", column: "A", driver: .postgres) == nil)
        #expect(CheckValues.values(of: "CHECK ((\"A\" = 'x'::text))", column: "A", driver: .postgres) == ["x"])
    }
}

/// From the constraint to the input of the column, and what is sent for it.
@Suite("Values of a check constraint on a server", .serialized)
struct CheckValuesServerTests {
    /// Expects the values, and `statement` to have asked for them. `prefix`
    /// stands before a text outside of the code page of the database, and
    /// `switchedOff` adds a check that the server does not enforce.
    private func expectValues(
        _ config: ConnectionConfig, _ table: TableRef, type: String = "varchar(20)", prefix: String = "",
        setup: [String] = [], switchedOff: [String] = [], cleanup: [String], statement: String
    ) async throws {
        let heard = Mutex<[String]>([])
        try await AlterationFixture.run(config, setup: setup, cleanup: cleanup) { fixture in
            try await fixture.rows("""
                CREATE TABLE \(fixture.session.dialect.qualifiedName(of: table)) (
                    id int, state \(type) CHECK (state IN (\(prefix)'new', \(prefix)'mở', \(prefix)'it''s')), size decimal(5,2),
                    CONSTRAINT size_\(table.name) CHECK (size IN (1, 2.5)), CONSTRAINT range_\(table.name) CHECK (id > 0)
                )
                """)
            for sql in switchedOff { try await fixture.rows(sql) }
            let detail = try await fixture.detail(table)
            let inputs = try await StatementText.$listener.withValue({ sql in heard.withLock { $0.append(sql) } }) {
                try await SchemaCatalog(session: fixture.session).columnInputs(of: detail)
            }
            #expect(inputs.isComplete)
            #expect(inputs.byName["state"]?.offered == ["new", "mở", "it's"] && inputs.byName["size"]?.offered == ["1", "2.5"])
            #expect(inputs.byName["id"]?.offered == [] && inputs.byName["size"]?.isNullable == true)
        }
        let statements = heard.withLock { $0 }
        #expect(statements.contains(statement), "\(statements)")
    }

    @Test func sqlite() async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-check-values-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        try await expectValues(
            .sqlite(path: path), TableRef(name: "t"), cleanup: [],
            statement: "SELECT sql FROM sqlite_schema WHERE type = 'table' AND name = 't'"
        )
    }

    @Test(.enabled(if: !TestServer.postgresFamily.isEmpty), arguments: TestServer.postgresFamily)
    func checksOfPostgresNameTheirValues(server: TestServer) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let schema = AlterationFixture.uniqueName("berry_checks")
        try await expectValues(
            AlterationFixture.config(.postgres, server), TableRef(database: schema, name: "t"), setup: ["CREATE SCHEMA \(schema)"],
            // PostgreSQL has it since version 18.
            switchedOff: ["""
                DO $$ BEGIN
                    IF current_setting('server_version_num')::int >= 180000 THEN
                        EXECUTE 'ALTER TABLE \(schema).t ADD CONSTRAINT off CHECK (state IN (''new'')) NOT ENFORCED';
                    END IF;
                END $$
                """],
            cleanup: ["DROP SCHEMA IF EXISTS \(schema) CASCADE"],
            statement: """
                SELECT pg_get_constraintdef(k.oid) FROM pg_constraint k
                WHERE k.conrelid = '"\(schema)"."t"'::regclass AND k.contype = 'c' ORDER BY k.conname
                """
        )
    }

    @Test(.enabled(if: !TestServer.mysqlFamily.isEmpty), arguments: TestServer.mysqlFamily)
    func checksOfMySQLNameTheirValues(server: TestServer) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let database = try #require(server.database), name = AlterationFixture.uniqueName("berry_checks")
        try await expectValues(
            AlterationFixture.config(.mysql, server), TableRef(database: database, name: name),
            // MariaDB has no such checks, and leaves out the comment.
            switchedOff: ["ALTER TABLE `\(name)` COMMENT 'x' /*!80016 , ADD CONSTRAINT `off_\(name)` CHECK (state IN ('new')) NOT ENFORCED */"],
            cleanup: ["DROP TABLE IF EXISTS `\(name)`"], statement: "SHOW CREATE TABLE `\(database)`.`\(name)`"
        )
    }

    @Test(.enabled(if: !TestServer.sqlServerFamily.isEmpty), arguments: TestServer.sqlServerFamily)
    func checksOfSQLServerNameTheirValues(server: TestServer) async throws {
        DriverRegistry.register(SQLServerDriver.self)
        let name = AlterationFixture.uniqueName("berry_checks")
        try await expectValues(
            AlterationFixture.config(.sqlserver, server), TableRef(database: "dbo", name: name), type: "nvarchar(20)", prefix: "N",
            switchedOff: [
                "ALTER TABLE dbo.\(name) ADD CONSTRAINT off_\(name) CHECK (state IN (N'new'))",
                "ALTER TABLE dbo.\(name) NOCHECK CONSTRAINT off_\(name)",
            ],
            cleanup: ["DROP TABLE IF EXISTS dbo.\(name)"],
            statement: """
                SELECT k.definition, k.is_disabled FROM sys.check_constraints k
                WHERE k.parent_object_id = OBJECT_ID('[dbo].[\(name)]') ORDER BY k.name
                """
        )
    }
}
