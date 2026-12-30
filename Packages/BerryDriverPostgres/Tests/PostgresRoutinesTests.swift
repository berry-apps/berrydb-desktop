import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverPostgres

@Suite("Statements about routines of Postgres")
struct PostgresRoutineStatementsTests {
    private let current = PostgresRoutineStatements(version: 160_000), thirteen = PostgresRoutineStatements(version: 130_000)
    private let app = SchemaScope.schemas(["app"])

    @Test func theListAsksForNoText() {
        #expect(current.functions(in: app) == """
            SELECT p.oid::bigint, n.nspname, p.proname || '(' || pg_catalog.pg_get_function_identity_arguments(p.oid) || ')', p.prokind::text, NULL::text, l.lanname, p.prosecdef,
                   pg_catalog.pg_get_userbyid(p.proowner), pg_catalog.to_json(p.proconfig)::text, p.xmin::text, p.prosqlbody IS NOT NULL,
                   CASE WHEN p.prokind = 'a' OR l.lanname IN ('c', 'internal') OR p.prosqlbody IS NOT NULL THEN NULL
                        ELSE pg_catalog.octet_length(p.prosrc) END
            FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
            JOIN pg_catalog.pg_language l ON l.oid = p.prolang
            WHERE n.nspname IN ('app') AND NOT EXISTS (SELECT 1 FROM pg_depend member
                        WHERE member.classid = 'pg_proc'::regclass AND member.objid = p.oid AND member.deptype = 'e')
              AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'i')
            ORDER BY n.nspname, p.proname, p.oid
            """)
        #expect(current.triggers(in: app) == """
            SELECT t.oid::bigint, n.nspname, t.tgname, 't', c.relname, t.tgtype, t.tgenabled::text, t.xmin::text
            FROM pg_catalog.pg_trigger t JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname IN ('app') AND NOT t.tgisinternal AND NOT EXISTS (SELECT 1 FROM pg_depend member
                        WHERE member.classid = 'pg_trigger'::regclass AND member.objid = t.oid AND member.deptype = 'e')
              AND t.tgparentid = 0
            ORDER BY n.nspname, c.relname, t.tgname
            """)
    }

    @Test func theSchemasThatAreNotReadAreAskedFor() {
        #expect(current.schemas(outside: app) == """
            SELECT n.nspname FROM pg_catalog.pg_namespace n
            WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast') AND n.nspname NOT LIKE 'pg!_temp!_%' ESCAPE '!' AND n.nspname NOT LIKE 'pg!_toast!_temp!_%' ESCAPE '!' AND NOT (n.nspname IN ('app'))
              AND (EXISTS (SELECT 1 FROM pg_catalog.pg_proc p WHERE p.pronamespace = n.oid AND NOT EXISTS (SELECT 1 FROM pg_depend member
                        WHERE member.classid = 'pg_proc'::regclass AND member.objid = p.oid AND member.deptype = 'e')
              AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'i'))
                OR EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
                           WHERE c.relnamespace = n.oid AND NOT t.tgisinternal AND NOT EXISTS (SELECT 1 FROM pg_depend member
                        WHERE member.classid = 'pg_trigger'::regclass AND member.objid = t.oid AND member.deptype = 'e')
              AND t.tgparentid = 0))
            ORDER BY n.nspname
            """)
    }

    @Test func triggersOfTheDatabaseAreAskedForInEveryScope() {
        #expect(current.eventTriggers() == """
            SELECT e.oid::bigint, NULL::text, e.evtname, 't', NULL::text, NULL::int, e.evtenabled::text, e.xmin::text
            FROM pg_catalog.pg_event_trigger e
            WHERE NOT EXISTS (SELECT 1 FROM pg_depend member
                        WHERE member.classid = 'pg_event_trigger'::regclass AND member.objid = e.oid AND member.deptype = 'e')
            ORDER BY e.evtname
            """)
        #expect(current.eventTriggers(named: [RoutineID(kind: .trigger, name: "it's"), RoutineID(kind: .trigger, name: "b")]) == """
            SELECT e.oid::bigint, NULL::text, e.evtname, 't', NULL::text,
                   (SELECT x.extname::text FROM pg_catalog.pg_depend d JOIN pg_catalog.pg_extension x ON x.oid = d.refobjid
                    WHERE d.classid = 'pg_event_trigger'::regclass AND d.objid = e.oid AND d.deptype = 'e' LIMIT 1)
            FROM pg_catalog.pg_event_trigger e
            WHERE e.evtname IN ('it''s', 'b')
            """)
    }

    @Test func versionThirteenIsNotAskedForAStandardBody() {
        #expect(thirteen.functions(in: app) == """
            SELECT p.oid::bigint, n.nspname, p.proname || '(' || pg_catalog.pg_get_function_identity_arguments(p.oid) || ')', p.prokind::text, NULL::text, l.lanname, p.prosecdef,
                   pg_catalog.pg_get_userbyid(p.proowner), pg_catalog.to_json(p.proconfig)::text, p.xmin::text, false,
                   CASE WHEN p.prokind = 'a' OR l.lanname IN ('c', 'internal') OR false THEN NULL
                        ELSE pg_catalog.octet_length(p.prosrc) END
            FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
            JOIN pg_catalog.pg_language l ON l.oid = p.prolang
            WHERE n.nspname IN ('app') AND NOT EXISTS (SELECT 1 FROM pg_depend member
                        WHERE member.classid = 'pg_proc'::regclass AND member.objid = p.oid AND member.deptype = 'e')
              AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'i')
            ORDER BY n.nspname, p.proname, p.oid
            """)
        #expect(thirteen.functionTexts([7]) == """
            SELECT p.oid::bigint, false,
                   CASE WHEN p.prokind = 'a' OR false THEN NULL ELSE pg_catalog.pg_get_functiondef(p.oid) END
            FROM pg_catalog.pg_proc p WHERE p.oid = ANY(ARRAY[7]::oid[])
            """)
        #expect(!thirteen.references(in: app).contains("prosqlbody"))
    }

    /// The column that tells a copy on a partition came with version 13.
    @Test func versionTwelveIsNotAskedForTheParentOfATrigger() {
        let twelve = PostgresRoutineStatements(version: 120_000)
        #expect(twelve.triggers(in: app) == """
            SELECT t.oid::bigint, n.nspname, t.tgname, 't', c.relname, t.tgtype, t.tgenabled::text, t.xmin::text
            FROM pg_catalog.pg_trigger t JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname IN ('app') AND NOT t.tgisinternal AND NOT EXISTS (SELECT 1 FROM pg_depend member
                        WHERE member.classid = 'pg_trigger'::regclass AND member.objid = t.oid AND member.deptype = 'e')
            ORDER BY n.nspname, c.relname, t.tgname
            """)
        #expect(!twelve.references(in: app).contains("tgparentid") && thirteen.references(in: app).contains("t.tgparentid = 0"))
    }

    @Test func aNameIsWrittenAsAText() {
        #expect(current.functions(named: [
            RoutineID(kind: .function, name: #"it's(x "my\type")"#, database: "app"), RoutineID(kind: .procedure, name: "p()", database: "b"),
        ]) == #"""
            SELECT p.oid::bigint, n.nspname, p.proname || '(' || pg_catalog.pg_get_function_identity_arguments(p.oid) || ')', p.prokind::text, NULL::text,
                   (SELECT x.extname::text FROM pg_catalog.pg_depend d JOIN pg_catalog.pg_extension x ON x.oid = d.refobjid
                    WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'e' LIMIT 1)
            FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
            WHERE (n.nspname, p.proname || '(' || pg_catalog.pg_get_function_identity_arguments(p.oid) || ')') IN (('app', E'it''s(x "my\\type")'), ('b', 'p()'))
            """#)
        #expect(current.triggers(named: [
            RoutineID(kind: .trigger, name: "it's", database: "app", table: TableRef(database: "app", name: "orders")),
        ]) == """
            SELECT t.oid::bigint, n.nspname, t.tgname, 't', c.relname, NULL::text
            FROM pg_catalog.pg_trigger t JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE NOT t.tgisinternal AND (n.nspname, c.relname, t.tgname) IN (('app', 'orders', 'it''s'))
            """)
    }

    @Test func aTextThatNeedsALockIsAskedForAlone() {
        #expect(current.functionTexts([7, 12]) == """
            SELECT p.oid::bigint, p.prosqlbody IS NOT NULL,
                   CASE WHEN p.prokind = 'a' OR p.prosqlbody IS NOT NULL THEN NULL ELSE pg_catalog.pg_get_functiondef(p.oid) END
            FROM pg_catalog.pg_proc p WHERE p.oid = ANY(ARRAY[7, 12]::oid[])
            """)
        #expect(current.triggerTexts([7]) == """
            SELECT t.oid::bigint, t.tgqual IS NOT NULL, CASE WHEN t.tgqual IS NULL THEN pg_catalog.pg_get_triggerdef(t.oid) END
            FROM pg_catalog.pg_trigger t WHERE t.oid = ANY(ARRAY[7]::oid[])
            """)
        #expect(current.functionText(7) == "SELECT pg_catalog.pg_get_functiondef(p.oid) FROM pg_catalog.pg_proc p WHERE p.oid = 7")
        #expect(current.triggerText(7) == "SELECT pg_catalog.pg_get_triggerdef(t.oid) FROM pg_catalog.pg_trigger t WHERE t.oid = 7")
        #expect(PostgresRoutineStatements.shortWait
            == "SELECT pg_catalog.set_config('lock_timeout', '250ms', true), pg_catalog.set_config('search_path', '', true)")
    }

    /// So that it equals the one of the list, whatever the language of the
    /// server.
    @Test func whatAColumnIsUsedByHasTheIdentityOfTheList() throws {
        let function = try PostgresIntrospector.routine(identity: #"["app", "it's(x \"my type\")", "p", null]"#)
        #expect(function == RoutineID(kind: .procedure, name: #"it's(x "my type")"#, database: "app"))
        let trigger = try PostgresIntrospector.routine(identity: #"["app", "touched", "t", "orders"]"#)
        #expect(trigger == RoutineID(kind: .trigger, name: "touched", database: "app", table: TableRef(database: "app", name: "orders")))
        #expect(throws: DriverError.self) { try PostgresIntrospector.routine(identity: "[]") }
    }

    /// The uses of a column are told also to an account that may not read
    /// `pg_proc`, so the statement does not name it as a table.
    @Test func whatAColumnIsUsedByIsNamedWithoutReadingItsCatalog() {
        let identity = PostgresRoutineStatements.identity(ofObject: "d")
        #expect(identity == """
            CASE WHEN d.classid IN ('pg_catalog.pg_proc'::regclass, 'pg_catalog.pg_trigger'::regclass) THEN (
                SELECT CASE i.type
                    WHEN 'trigger' THEN json_build_array(i.object_names[1], i.object_names[3], 't'::text, i.object_names[2])
                    ELSE json_build_array(
                        i.object_names[1], i.object_names[2] || '(' || pg_catalog.pg_get_function_identity_arguments(d.objid) || ')',
                        CASE i.type WHEN 'procedure' THEN 'p'::text WHEN 'aggregate' THEN 'a'::text ELSE 'f'::text END, NULL::text)
                    END::text
                FROM pg_catalog.pg_identify_object_as_address(d.classid, d.objid, 0) i
                WHERE i.object_names IS NOT NULL) END
            """)
        let statement = PostgresIntrospector.dependentsSQL(ofColumnsOf: 7)
        #expect(statement.contains("min(\(identity))"))
        for table in ["pg_proc", "pg_trigger"] {
            #expect(!statement.contains("FROM \(table)") && !statement.contains("JOIN \(table)"))
            #expect(!statement.contains("FROM pg_catalog.\(table)") && !statement.contains("JOIN pg_catalog.\(table)"))
        }
    }

    @Test func theReferencesAreOneStatement() {
        #expect(current.references(in: app) == """
            SELECT n.nspname::text, p.proname || '(' || pg_catalog.pg_get_function_identity_arguments(p.oid) || ')', p.prokind::text, NULL::text, p.prokind = 'a', u.home, u.title, u.kind, u.part
            FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
            LEFT JOIN (
                SELECT d.objid, n.nspname::text, p.proname || '(' || pg_catalog.pg_get_function_identity_arguments(p.oid) || ')', p.prokind::text, NULL::text
                FROM pg_catalog.pg_depend d JOIN pg_catalog.pg_proc p ON p.oid = d.refobjid
                JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
                WHERE d.classid = 'pg_proc'::regclass AND d.refclassid = 'pg_proc'::regclass AND d.deptype = 'n'
                UNION ALL
                SELECT d.objid, n.nspname::text, c.relname::text, 'r', a.attname::text
                FROM pg_catalog.pg_depend d JOIN pg_catalog.pg_class c ON c.oid = d.refobjid
                JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                LEFT JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum = d.refobjsubid AND a.attnum > 0
                WHERE d.classid = 'pg_proc'::regclass AND d.refclassid = 'pg_class'::regclass AND d.deptype = 'n'
                  AND c.relkind IN ('r', 'p', 'v', 'm', 'f', 'S')
            ) u(id, home, title, kind, part) ON u.id = p.oid
            WHERE n.nspname IN ('app') AND NOT EXISTS (SELECT 1 FROM pg_depend member
                        WHERE member.classid = 'pg_proc'::regclass AND member.objid = p.oid AND member.deptype = 'e')
              AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'i')
              AND (p.prokind = 'a' OR u.id IS NOT NULL)
            UNION ALL
            SELECT n.nspname::text, t.tgname::text, 't', c.relname::text, true,
                   f.nspname::text, p.proname || '(' || pg_catalog.pg_get_function_identity_arguments(p.oid) || ')', p.prokind::text, NULL::text
            FROM pg_catalog.pg_trigger t JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            JOIN (
                SELECT own.oid, own.tgfoid FROM pg_catalog.pg_trigger own
                UNION
                SELECT d.objid, d.refobjid FROM pg_catalog.pg_depend d
                WHERE d.classid = 'pg_trigger'::regclass AND d.refclassid = 'pg_proc'::regclass AND d.deptype = 'n'
            ) u(id, called) ON u.id = t.oid
            JOIN pg_catalog.pg_proc p ON p.oid = u.called JOIN pg_catalog.pg_namespace f ON f.oid = p.pronamespace
            WHERE n.nspname IN ('app') AND NOT t.tgisinternal AND NOT EXISTS (SELECT 1 FROM pg_depend member
                        WHERE member.classid = 'pg_trigger'::regclass AND member.objid = t.oid AND member.deptype = 'e')
              AND t.tgparentid = 0
            UNION ALL
            SELECT NULL::text, e.evtname::text, 't', NULL::text, true,
                   n.nspname::text, p.proname || '(' || pg_catalog.pg_get_function_identity_arguments(p.oid) || ')', p.prokind::text, NULL::text
            FROM pg_catalog.pg_event_trigger e JOIN pg_catalog.pg_proc p ON p.oid = e.evtfoid
            JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
            WHERE NOT EXISTS (SELECT 1 FROM pg_depend member
                        WHERE member.classid = 'pg_event_trigger'::regclass AND member.objid = e.oid AND member.deptype = 'e')
            ORDER BY 1, 2, 3, 4, 6, 7, 8, 9
            """)
    }
}

/// Runs on every PostgreSQL server that is set, in a schema of its own;
/// skipped when none is.
@Suite("Routines on Postgres", .serialized, .enabled(if: !TestServer.postgresFamily.isEmpty))
struct PostgresRoutinesTests {
    private static let shop = "bd_routines", role = "bd_routines_reader"
    private static let scope = SchemaScope.schemas([shop])

    private func connect(
        _ server: TestServer, as user: String? = nil, password: String? = nil
    ) async throws -> PostgresDriverConnection {
        try await PostgresDriverConnection(config: ConnectionConfig(
            driver: .postgres, name: "routines", host: server.host, port: server.port,
            username: user ?? server.username, password: password ?? server.password, database: server.database
        ))
    }

    /// Creates `statements` in an empty schema, which is dropped again, also
    /// when `body` throws.
    private func withSchema(
        _ server: TestServer, _ statements: [String], _ body: (PostgresDriverConnection) async throws -> Void
    ) async throws {
        let connection = try await connect(server)
        func exec(_ statements: [String]) async throws {
            for sql in statements { for try await _ in connection.execute(sql) {} }
        }
        let drop = "DROP SCHEMA IF EXISTS \(Self.shop) CASCADE"
        do {
            try await exec([drop, "CREATE SCHEMA \(Self.shop)", "SET search_path = \(Self.shop)"] + statements)
            try await body(connection)
        } catch {
            try? await exec([drop])
            await connection.close()
            throw error
        }
        try await exec([drop])
        await connection.close()
    }

    /// `introspector` is one of any engine, which has none of these readings.
    private func reader(_ connection: PostgresDriverConnection) throws -> PostgresIntrospector {
        try #require(connection.introspector as? PostgresIntrospector)
    }

    private func table(_ name: String) -> TableRef { TableRef(database: Self.shop, name: name) }

    private func routine(_ name: String, _ kind: RoutineID.Kind = .function) -> RoutineID {
        RoutineID(kind: kind, name: name, database: Self.shop)
    }

    private func trigger(_ name: String, on table: String) -> RoutineID {
        RoutineID(kind: .trigger, name: name, database: Self.shop, table: self.table(table))
    }

    private func entry(_ id: RoutineID, in listing: RoutineListing) throws -> RoutineEntry {
        try #require(listing.entries.first { $0.id == id })
    }

    private static let orders = "CREATE TABLE orders (id int PRIMARY KEY, total int, placed date)"
    private static let stamp = "CREATE FUNCTION stamp() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NEW; END'"
    private static let standard = "CREATE FUNCTION total_of(wanted int) RETURNS int LANGUAGE sql RETURN (SELECT total FROM orders WHERE id = wanted)"

    // MARK: - The list

    @Test(arguments: TestServer.postgresFamily)
    func overloadsAreTwoRoutines(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE FUNCTION price(a int) RETURNS int LANGUAGE sql AS 'SELECT 1'",
            "CREATE FUNCTION price(a text) RETURNS int LANGUAGE sql AS 'SELECT 22'",
            "CREATE PROCEDURE settle() LANGUAGE sql AS 'SELECT 1'",
            "CREATE AGGREGATE largest(int) (SFUNC = int4larger, STYPE = int)",
            "CREATE TYPE span AS RANGE (SUBTYPE = int)",
            "CREATE FUNCTION symbol(int, int) RETURNS int LANGUAGE internal AS 'int4larger'",
        ]) { connection in
            let introspector = try reader(connection)
            let listing = try await introspector.routines(in: Self.scope)
            let whole = routine("price(a integer)"), written = routine("price(a text)")
            let settle = routine("settle()", .procedure), largest = routine("largest(integer)", .aggregate)
            let symbol = routine("symbol(integer, integer)")
            #expect(listing.entries.map(\.id) == [largest, whole, written, settle, symbol])
            #expect(Set(listing.serverIDs.keys) == Set(listing.entries.map(\.id)))
            #expect(try entry(whole, in: listing).textBytes == 8 && entry(written, in: listing).textBytes == 9)
            #expect(try entry(whole, in: listing).facts.language == "sql" && entry(whole, in: listing).facts.runsAs == .caller)
            #expect(listing.entries.filter { $0.mark == nil || $0.isRebuilt }.isEmpty)
            #expect(try entry(largest, in: listing).gap == .notGiven && entry(largest, in: listing).textBytes == nil)
            // Its source is the name of a symbol, which is no size of a text.
            #expect(try entry(symbol, in: listing).textBytes == nil && entry(symbol, in: listing).gap == nil)

            // The sidebar and this list point at the same objects. Only the
            // sidebar has the constructors of the range type.
            let shown = try await introspector.objects(in: Self.shop).filter { $0.kind == .function || $0.kind == .procedure }.map(\.name)
            #expect(shown.filter { !$0.hasPrefix("span") } == [whole, written, settle, symbol].map(\.name))

            let texts = try await introspector.routineTexts(of: listing.entries.map(\.id), in: listing)
            #expect(texts.count == 5 && texts[largest]?.gap == .notGiven && texts[largest]?.text == nil)
            #expect(texts[whole]?.text?.contains("SELECT 1") == true && texts[written]?.text?.contains("SELECT 22") == true)
            #expect(texts[settle]?.text?.hasPrefix("CREATE OR REPLACE PROCEDURE \(Self.shop).settle()") == true && texts[settle]?.gap == nil)
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func twoTablesCanHaveTriggersOfOneName(server: TestServer) async throws {
        try await withSchema(server, [
            Self.orders, "CREATE TABLE items (id int)", "CREATE VIEW recent AS SELECT id FROM orders", Self.stamp,
            "CREATE TRIGGER stamped BEFORE INSERT OR UPDATE OF total ON orders FOR EACH ROW EXECUTE FUNCTION stamp()",
            "CREATE TRIGGER stamped AFTER DELETE ON items FOR EACH ROW EXECUTE FUNCTION stamp()",
            "CREATE TRIGGER emptied AFTER TRUNCATE ON items FOR EACH STATEMENT EXECUTE FUNCTION stamp()",
            "CREATE TRIGGER stamped INSTEAD OF INSERT ON recent FOR EACH ROW EXECUTE FUNCTION stamp()",
        ]) { connection in
            let introspector = try reader(connection)
            let listing = try await introspector.routines(in: Self.scope)
            let triggers = listing.entries.filter { $0.id.kind == .trigger }
            #expect(triggers.map(\.id) == [
                trigger("emptied", on: "items"), trigger("stamped", on: "items"), trigger("stamped", on: "orders"), trigger("stamped", on: "recent"),
            ])
            #expect(triggers.map(\.facts.timing) == ["AFTER", "AFTER", "BEFORE", "INSTEAD OF"])
            #expect(triggers.map(\.facts.events) == [[], [.delete], [.insert, .update], [.insert]])
            #expect(triggers.map(\.facts.isDisabled) == [false, false, false, false])

            let texts = try await introspector.routineTexts(of: triggers.map(\.id), in: listing)
            #expect(texts[trigger("stamped", on: "items")]?.text?.contains("AFTER DELETE ON \(Self.shop).items") == true)
            #expect(texts[trigger("stamped", on: "orders")]?.text?.contains("ON \(Self.shop).orders") == true)
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aFunctionOfAnExtensionIsLeftOut(server: TestServer) async throws {
        try await withSchema(server, [Self.stamp, "CREATE EXTENSION tcn SCHEMA \(Self.shop)"]) { connection in
            let listing = try await reader(connection).routines(in: Self.scope)
            #expect(listing.entries.map(\.id) == [routine("stamp()")])
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aFunctionOfAnExtensionHasAReason(server: TestServer) async throws {
        try await withSchema(server, [Self.stamp, "CREATE EXTENSION tcn SCHEMA \(Self.shop)"]) { connection in
            let introspector = try reader(connection)
            let listing = try await introspector.routines(in: Self.scope)
            _ = try await connection.queryAll("CREATE FUNCTION later() RETURNS int LANGUAGE sql AS 'SELECT 1'")
            let member = routine("triggered_change_notification()"), later = routine("later()")
            // The kind counts too: there is no procedure of that name.
            let texts = try await introspector.routineTexts(of: [member, later, routine("gone()"), routine("later()", .procedure)], in: listing)
            #expect(Set(texts.keys) == [member, later])
            #expect(texts[member] == RoutineText(form: .statement, gap: .partOfExtension("tcn")))
            #expect(texts[later]?.text?.contains("SELECT 1") == true)
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aTriggerOnAPartitionIsListedOnce(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TABLE sales (id int) PARTITION BY RANGE (id)",
            "CREATE TABLE sales_1 PARTITION OF sales FOR VALUES FROM (0) TO (10)", Self.stamp,
            "CREATE TRIGGER stamped AFTER INSERT ON sales FOR EACH ROW EXECUTE FUNCTION stamp()",
            "CREATE TRIGGER own AFTER INSERT ON sales_1 FOR EACH ROW EXECUTE FUNCTION stamp()",
        ]) { connection in
            let listing = try await reader(connection).routines(in: Self.scope)
            let expected = [trigger("stamped", on: "sales"), trigger("own", on: "sales_1")]
            #expect(listing.entries.map(\.id).filter { $0.kind == .trigger } == expected)
            let named = try #require(try await reader(connection).namedReferences(in: Self.scope))
            #expect(Set(named.keys) == Set(expected))
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aDisabledTriggerIsListed(server: TestServer) async throws {
        let names = ["always", "never", "plain", "replica"]
        try await withSchema(server, [Self.orders, Self.stamp] + names.map {
            "CREATE TRIGGER \($0) AFTER INSERT ON orders FOR EACH ROW EXECUTE FUNCTION stamp()"
        } + [
            "ALTER TABLE orders ENABLE ALWAYS TRIGGER always", "ALTER TABLE orders DISABLE TRIGGER never",
            "ALTER TABLE orders ENABLE REPLICA TRIGGER replica",
        ]) { connection in
            let triggers = try await reader(connection).routines(in: Self.scope).entries.filter { $0.id.kind == .trigger }
            #expect(triggers.map(\.id.name) == names)
            #expect(triggers.map(\.facts.isDisabled) == [false, true, false, true])
        }
    }

    /// They run for no statement of any suite: nothing creates a conversion.
    @Test(arguments: TestServer.postgresFamily)
    func anEventTriggerIsListed(server: TestServer) async throws {
        let on = "ON ddl_command_start WHEN TAG IN ('CREATE CONVERSION') EXECUTE FUNCTION \(Self.shop).watch()"
        try await withSchema(server, [
            "CREATE FUNCTION watch() RETURNS event_trigger LANGUAGE plpgsql AS 'BEGIN END'",
            "CREATE EVENT TRIGGER bd_routines_off \(on)", "CREATE EVENT TRIGGER bd_routines_on \(on)",
            "ALTER EVENT TRIGGER bd_routines_off DISABLE",
        ]) { connection in
            let introspector = try reader(connection)
            let off = RoutineID(kind: .trigger, name: "bd_routines_off"), on = RoutineID(kind: .trigger, name: "bd_routines_on")
            // They belong to the database and not to a schema.
            for scope in [Self.scope, .allUserSchemas, .schemas([])] {
                let listing = try await introspector.routines(in: scope)
                #expect(try entry(off, in: listing).facts == RoutineFacts(settings: [], events: [], isDisabled: true))
                #expect(try entry(on, in: listing).facts == RoutineFacts(settings: [], events: [], isDisabled: false))
                #expect(try entry(on, in: listing).gap == .notGiven && entry(on, in: listing).mark != nil)
            }
            let listing = try await introspector.routines(in: Self.scope)
            let gone = RoutineID(kind: .trigger, name: "bd_routines_gone")
            let texts = try await introspector.routineTexts(of: [on, gone], in: listing)
            #expect(texts == [on: RoutineText(form: .statement, gap: .notGiven)])
            let named = try #require(try await introspector.namedReferences(in: Self.scope))
            #expect(named[on] == RoutineUses(
                uses: [RoutineUse(target: .routine(routine("watch()")), action: .calls, basis: .server)], gaps: []
            ))
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aSearchPathOfTheFunctionIsKept(server: TestServer) async throws {
        try await withSchema(server, [
            """
            CREATE FUNCTION guarded() RETURNS int LANGUAGE sql SECURITY DEFINER
                SET search_path = \(Self.shop), pg_temp SET application_name = 'a, "b"' AS 'SELECT 1'
            """,
        ]) { connection in
            let listing = try await reader(connection).routines(in: Self.scope)
            let facts = try entry(routine("guarded()"), in: listing).facts
            #expect(facts.settings == ["search_path=\(Self.shop), pg_temp", #"application_name=a, "b""#])
            #expect(facts.runsAs == .owner(server.username))
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aTriggerAndAStandardBodyAreRebuilt(server: TestServer) async throws {
        try await withSchema(server, [
            Self.orders, Self.stamp, Self.standard, "CREATE TRIGGER stamped AFTER INSERT ON orders FOR EACH ROW EXECUTE FUNCTION stamp()",
        ]) { connection in
            let introspector = try reader(connection)
            let listing = try await introspector.routines(in: Self.scope)
            let standard = routine("total_of(wanted integer)"), stamped = trigger("stamped", on: "orders")
            #expect(Set(listing.entries.filter { $0.isRebuilt }.map(\.id)) == [standard, stamped])
            #expect(try entry(standard, in: listing).gap == nil && entry(standard, in: listing).textBytes == nil)

            // Without a scope nothing would limit the wait for a lock.
            let unlimited = try await introspector.routineTexts(of: [standard, stamped], in: listing)
            #expect(unlimited[standard]?.gap == .notReadYet && unlimited[stamped]?.gap == nil)

            #expect(await connection.boundEachStatement(by: .seconds(30)))
            let texts = try await introspector.routineTexts(of: [standard, stamped], in: listing)
            #expect(texts[standard]?.text?.contains("FROM \(Self.shop).orders") == true && texts[standard]?.gap == nil)
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aNarrowScopeNamesTheSchemasThatAreNotRead(server: TestServer) async throws {
        try await withSchema(server, [Self.stamp]) { connection in
            let introspector = try reader(connection)
            let none = try await introspector.routines(in: .schemas([]))
            let outside = none.gaps.compactMap { gap -> [String]? in
                guard case .outsideScope(let names) = gap else { return nil }
                return names
            }
            #expect(none.entries.isEmpty && outside.count == 1 && outside.first?.contains(Self.shop) == true)
            let own = try await introspector.routines(in: Self.scope)
            #expect(!own.gaps.contains { gap in
                guard case .outsideScope(let names) = gap else { return true }
                return names.contains(Self.shop)
            })
            #expect(try await introspector.routines(in: .allUserSchemas).gaps.isEmpty)

            // There is nothing to miss in a schema without a routine.
            _ = try await connection.queryAll("DROP FUNCTION stamp()")
            let empty = try await introspector.routines(in: .schemas([])).gaps
            #expect(!empty.contains { gap in
                guard case .outsideScope(let names) = gap else { return false }
                return names.contains(Self.shop)
            })
        }
    }

    // MARK: - What the server names

    @Test(arguments: TestServer.postgresFamily)
    func aBodyInStandardFormHasReferencesOfTheServer(server: TestServer) async throws {
        try await withSchema(server, [
            Self.orders, Self.standard,
            "CREATE FUNCTION twice(wanted int) RETURNS int LANGUAGE sql RETURN 2 * total_of(wanted)",
            "CREATE FUNCTION nothing() RETURNS int LANGUAGE sql RETURN 1",
            "CREATE FUNCTION again(n int DEFAULT total_of(1)) RETURNS int LANGUAGE sql RETURN total_of(n)",
            "CREATE FUNCTION built() RETURNS xml LANGUAGE sql RETURN query_to_xml('SELECT * FROM orders', true, false, '')",
            "CREATE AGGREGATE summed(int) (SFUNC = int4pl, STYPE = int, FINALFUNC = twice)",
        ]) { connection in
            let named = try #require(try await reader(connection).namedReferences(in: Self.scope))
            let standard = routine("total_of(wanted integer)"), twice = routine("twice(wanted integer)")
            #expect(named[standard]?.uses == ["id", "total"].map {
                RoutineUse(target: .object(table("orders")), column: $0, action: .uses, basis: .server)
            })
            #expect(named[twice]?.uses == [RoutineUse(target: .routine(standard), action: .uses, basis: .server)])
            #expect(named[routine("again(n integer)")]?.uses == named[twice]?.uses)
            // The server names nothing for either, and the second reads a table.
            #expect(named[routine("nothing()")] == nil && named[routine("built()")] == nil)
            #expect(named[routine("summed(integer)", .aggregate)]?.uses == [RoutineUse(target: .routine(twice), action: .uses, basis: .server)])
            // A body can also build a statement, which only its text tells.
            #expect(named.count == 4 && named[standard]?.gaps == [.notReadYet] && named[twice]?.gaps == [.notReadYet])
            #expect(named[routine("summed(integer)", .aggregate)]?.isReadInFull == true)
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aBodyInAStringHasNoneAndSaysSo(server: TestServer) async throws {
        try await withSchema(server, [
            Self.orders, "CREATE SEQUENCE numbers", Self.stamp,
            "CREATE FUNCTION counted() RETURNS bigint LANGUAGE sql AS 'SELECT count(*) FROM orders'",
            "CREATE FUNCTION numbered(n bigint DEFAULT nextval('numbers')) RETURNS bigint LANGUAGE sql AS 'SELECT count(*) FROM orders'",
            "CREATE FUNCTION is_large(n int) RETURNS boolean LANGUAGE sql AS 'SELECT n > 9'",
            "CREATE TRIGGER stamped AFTER INSERT ON orders FOR EACH ROW WHEN (is_large(NEW.total)) EXECUTE FUNCTION stamp()",
        ]) { connection in
            let named = try #require(try await reader(connection).namedReferences(in: Self.scope))
            // Not in the answer: the server names nothing for it.
            #expect(named[routine("counted()")] == nil)
            #expect(named[routine("numbered(n bigint)")] == RoutineUses(
                uses: [RoutineUse(target: .object(table("numbers")), action: .uses, basis: .server)], gaps: [.notReadYet]
            ))
            #expect(named[trigger("stamped", on: "orders")] == RoutineUses(uses: [routine("is_large(n integer)"), routine("stamp()")].map {
                RoutineUse(target: .routine($0), action: .calls, basis: .server)
            }, gaps: []))
            #expect(named.count == 2)
        }
    }

    // MARK: - Rights, locks and statements

    @Test(arguments: TestServer.postgresFamily)
    func aRoleWithoutRightsReadsTheSame(server: TestServer) async throws {
        try await withSchema(server, [
            Self.orders, Self.stamp, Self.standard,
            "CREATE FUNCTION hidden() RETURNS int LANGUAGE sql AS 'SELECT 1'", "REVOKE EXECUTE ON FUNCTION hidden() FROM PUBLIC",
            "CREATE TRIGGER stamped AFTER INSERT ON orders FOR EACH ROW EXECUTE FUNCTION stamp()",
            "DROP ROLE IF EXISTS \(Self.role)", "CREATE ROLE \(Self.role) LOGIN PASSWORD 'berrypass'",
        ]) { owner in
            let reader = try await connect(server, as: Self.role, password: "berrypass")
            let read: Result<Reading, any Error>
            do { read = .success(try await reading(reader)) } catch { read = .failure(error) }
            await reader.close()
            _ = try await owner.queryAll("DROP ROLE \(Self.role)")
            let own = try await reading(owner), other = try read.get()
            #expect(own.entries.count == 4 && other.entries == own.entries)
            #expect(!own.gaps.contains(.missingRight(nil)) && !other.gaps.contains(.missingRight(nil)))
            #expect(other.texts == own.texts && other.named == own.named)
        }
    }

    /// The right is taken away inside a transaction, so no other test meets
    /// it.
    @Test(arguments: TestServer.postgresFamily)
    func aRoleThatMayNotReadFunctionsStillLearnsWhatUsesAColumn(server: TestServer) async throws {
        try await withSchema(server, [
            Self.orders, Self.stamp, "CREATE VIEW totals AS SELECT total FROM orders",
            "CREATE TRIGGER stamped AFTER UPDATE OF total ON orders FOR EACH ROW EXECUTE FUNCTION stamp()",
            "DROP ROLE IF EXISTS \(Self.role)", "CREATE ROLE \(Self.role)",
        ]) { connection in
            func dependents() async throws -> [ColumnDependent] {
                try await reader(connection).columnDependents(of: table("orders"), columns: ["total"], rules: nil) ?? []
            }
            let own = try await dependents()
            for sql in [
                "BEGIN", "REVOKE SELECT ON pg_catalog.pg_proc FROM PUBLIC",
                // Without it the server puts the schema before each name.
                "GRANT USAGE ON SCHEMA \(Self.shop) TO \(Self.role)", "SET LOCAL ROLE \(Self.role)",
            ] {
                _ = try await connection.queryAll(sql)
            }
            let refused: Result<[ColumnDependent], any Error>
            do { refused = .success(try await dependents()) } catch { refused = .failure(error) }
            let may = try? await connection.queryAll("SELECT has_table_privilege('pg_catalog.pg_proc', 'SELECT')")
            _ = try await connection.queryAll("ROLLBACK")
            _ = try await connection.queryAll("DROP ROLE \(Self.role)")
            #expect(may?.first?.first == .bool(false))
            let read = try refused.get()
            #expect(read == own && read.contains { $0.name.contains("totals") })
            #expect(read.compactMap(\.routine) == [trigger("stamped", on: "orders")])
        }
    }

    private struct Reading {
        var entries: [RoutineEntry], gaps: [RoutineGap], texts: [RoutineID: RoutineText], named: [RoutineID: RoutineUses]?
    }

    /// In the scopes of the metadata connection, where the texts do not depend
    /// on the search path.
    private func reading(_ connection: PostgresDriverConnection) async throws -> Reading {
        #expect(await connection.boundEachStatement(by: .seconds(30)))
        let introspector = try reader(connection)
        let listing = try await introspector.routines(in: Self.scope)
        return Reading(
            entries: listing.entries, gaps: listing.gaps,
            texts: try await introspector.routineTexts(of: listing.entries.map(\.id), in: listing),
            named: try await introspector.namedReferences(in: Self.scope)
        )
    }

    /// Somebody else holds the strongest lock on the table. The two texts that
    /// need one there give up, and a scope around the reading goes on.
    @Test(arguments: TestServer.postgresFamily)
    func aLockedTextLeavesTheOthers(server: TestServer) async throws {
        try await withSchema(server, [
            Self.orders, Self.stamp, Self.standard, "CREATE FUNCTION counted() RETURNS bigint LANGUAGE sql AS 'SELECT count(*) FROM orders'",
            "CREATE TRIGGER stamped AFTER INSERT ON orders FOR EACH ROW EXECUTE FUNCTION stamp()",
            "CREATE TRIGGER large AFTER INSERT ON orders FOR EACH ROW WHEN (NEW.total > 9) EXECUTE FUNCTION stamp()",
        ]) { owner in
            let reader = try await connect(server)
            let read: Result<Reading, any Error>
            do {
                for sql in ["BEGIN", "LOCK TABLE orders IN ACCESS EXCLUSIVE MODE"] { for try await _ in owner.execute(sql) {} }
                for try await _ in reader.execute("SET lock_timeout = '10s'") {}
                #expect(await reader.boundEachStatement(by: .seconds(30)))
                read = .success(try await reader.withCatalogReads { try await reading(reader) })
            } catch {
                read = .failure(error)
            }
            for try await _ in owner.execute("ROLLBACK") {}
            await reader.close()
            let result = try read.get()
            #expect(result.entries.count == 5 && result.texts.count == 5 && result.named?.count == 3)
            #expect(result.entries.filter { $0.gap != nil }.isEmpty)
            let locked: Set = [routine("total_of(wanted integer)"), trigger("large", on: "orders")]
            #expect(Set(result.texts.filter { $0.value.gap == .locked }.keys) == locked)
            #expect(Set(result.texts.filter { $0.value.text == nil }.keys) == locked)

            // The lock is gone, so a later reading has them.
            let later = try await reading(owner).texts
            #expect(later[trigger("large", on: "orders")]?.text?.contains("WHEN (") == true)
            #expect(later.values.filter { $0.text == nil }.isEmpty)
        }
    }

    /// A scope around the reading is a transaction that is still open, and
    /// what it locked would be seen here.
    @Test(arguments: TestServer.postgresFamily)
    func noTextLeavesALock(server: TestServer) async throws {
        try await withSchema(server, [
            Self.orders, Self.stamp, Self.standard,
            "CREATE TRIGGER large AFTER INSERT ON orders FOR EACH ROW WHEN (NEW.total > 9) EXECUTE FUNCTION stamp()",
        ]) { connection in
            #expect(await connection.boundEachStatement(by: .seconds(30)))
            let (read, locks) = try await connection.withCatalogReads {
                let read = try await reading(connection)
                let locks = try await connection.queryAll("""
                    SELECT count(*) FROM pg_locks WHERE pid = pg_backend_pid() AND relation = '\(Self.shop).orders'::regclass
                    """)
                return (read, locks)
            }
            #expect(read.texts.count == 3 && read.texts.values.filter { $0.text == nil }.isEmpty)
            #expect(locks == [[.int(0)]])
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aLaterCallReadsTheRest(server: TestServer) async throws {
        let most = PostgresIntrospector.lockingTextsAtOnce
        try await withSchema(server, [
            Self.orders,
            """
            DO $$ BEGIN FOR i IN 1..\(most + 1) LOOP
                EXECUTE format('CREATE FUNCTION f%s() RETURNS bigint LANGUAGE sql RETURN (SELECT count(*) FROM orders)', i);
            END LOOP; END $$
            """,
        ]) { connection in
            #expect(await connection.boundEachStatement(by: .seconds(30)))
            let introspector = try reader(connection)
            let listing = try await introspector.routines(in: Self.scope)
            let first = try await introspector.routineTexts(of: listing.entries.map(\.id), in: listing)
            let rest = first.filter { $0.value.gap == .notReadYet }.map(\.key)
            #expect(first.count == most + 1 && first.values.filter { $0.text != nil }.count == most && rest.count == 1)
            let second = try await introspector.routineTexts(of: rest, in: listing)
            #expect(second.count == 1 && second.values.filter { $0.text == nil }.isEmpty)
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func aTextThatNeedsALockHasATransactionOfItsOwn(server: TestServer) async throws {
        try await withSchema(server, [Self.orders, Self.stamp, Self.standard]) { connection in
            #expect(await connection.boundEachStatement(by: .seconds(30)))
            let introspector = try reader(connection)
            let listing = try await introspector.routines(in: Self.scope)
            let oids = listing.serverIDs.values.sorted()
            let standardID = try #require(listing.serverIDs[routine("total_of(wanted integer)")])
            let version = try #require(try await connection.queryAll("SELECT current_setting('server_version_num')::bigint").first?.integer(0))
            let statements = PostgresRoutineStatements(version: version)
            let heard = Heard()
            _ = try await StatementText.$listener.withValue({ heard.add($0) }) {
                try await introspector.routineTexts(of: listing.entries.map(\.id), in: listing)
            }
            #expect(heard.texts == [
                "SELECT current_setting('server_version_num')::bigint",
                "BEGIN READ ONLY", "SET LOCAL statement_timeout = '30000ms'",
                "SET LOCAL search_path = ''", statements.functionTexts(oids), "COMMIT",
                "BEGIN READ ONLY", "SET LOCAL statement_timeout = '30000ms'",
                PostgresRoutineStatements.shortWait, statements.functionText(standardID), "COMMIT",
            ])
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func nothingElseIsSent(server: TestServer) async throws {
        try await withSchema(server, [
            Self.orders, Self.stamp, "CREATE TRIGGER stamped AFTER INSERT ON orders FOR EACH ROW EXECUTE FUNCTION stamp()",
        ]) { connection in
            let version = try #require(try await connection.queryAll("SELECT current_setting('server_version_num')::bigint").first?.integer(0))
            let statements = PostgresRoutineStatements(version: version)
            let gone = [routine("gone()")], lost = [trigger("lost", on: "orders")]
            let heard = Heard()
            let listing = try await StatementText.$listener.withValue({ heard.add($0) }) {
                let listing = try await reader(connection).routines(in: Self.scope)
                _ = try await reader(connection).routineTexts(of: listing.entries.map(\.id) + gone + lost, in: listing)
                _ = try await reader(connection).namedReferences(in: Self.scope)
                return listing
            }
            let functionID = try #require(listing.serverIDs[routine("stamp()")])
            let triggerID = try #require(listing.serverIDs[trigger("stamped", on: "orders")])
            let asksVersion = "SELECT current_setting('server_version_num')::bigint"
            #expect(heard.texts == [
                asksVersion, statements.functions(in: Self.scope), statements.triggers(in: Self.scope), statements.eventTriggers(),
                statements.schemas(outside: Self.scope),
                asksVersion, statements.functions(named: gone), statements.functionTexts([functionID]),
                statements.triggers(named: lost), statements.triggerTexts([triggerID]),
                asksVersion, statements.references(in: Self.scope),
            ])
        }
    }

    /// The events of a table's triggers share their bits with this list.
    @Test(arguments: TestServer.postgresFamily)
    func theTriggersOfATableAreAskedForAsBefore(server: TestServer) async throws {
        try await withSchema(server, [
            Self.orders, Self.stamp, "CREATE TRIGGER stamped AFTER INSERT OR DELETE ON orders FOR EACH ROW EXECUTE FUNCTION stamp()",
        ]) { connection in
            let heard = Heard()
            let triggers = try await StatementText.$listener.withValue({ heard.add($0) }) {
                try await reader(connection).triggers(of: table("orders"))
            }
            #expect(triggers == [TableTrigger(name: "stamped", events: [.insert, .delete])])
            #expect(heard.texts.count == 1)
            #expect(heard.texts.first?.contains(
                "JOIN (VALUES (4, 'INSERT'), (8, 'DELETE'), (16, 'UPDATE')) AS e(bit, name) ON t.tgtype::int & e.bit <> 0\n"
            ) == true)
        }
    }

    /// Within a reading of the catalog the names in a text do not depend on
    /// the search path of the session, which is as before afterwards.
    @Test(arguments: TestServer.postgresFamily)
    func aTextNamesItsSchemas(server: TestServer) async throws {
        try await withSchema(server, [
            "CREATE TYPE state AS ENUM ('open')", "CREATE FUNCTION stated(s state) RETURNS int LANGUAGE sql AS 'SELECT 1'",
        ]) { connection in
            #expect(await connection.boundEachStatement(by: .seconds(30)))
            let introspector = try reader(connection)
            let listing = try await introspector.routines(in: Self.scope)
            let stated = routine("stated(s state)")
            let texts = try await introspector.routineTexts(of: [stated], in: listing)
            #expect(texts[stated]?.text?.contains("stated(s \(Self.shop).state)") == true)
            #expect(try await connection.queryAll("SHOW search_path") == [[.text(Self.shop)]])
        }
    }
}
