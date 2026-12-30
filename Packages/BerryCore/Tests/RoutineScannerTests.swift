import BerryDriverKit
import Testing

@testable import BerryCore

/// A routine in the words of each engine, and what the scanner finds in it.
struct ScannedRoutine {
    let driver: DriverID
    var objects: [SchemaObject]
    var routines: [RoutineID] = []
    var id: RoutineID
    var facts = RoutineFacts(settings: [], events: [])
    var form = RoutineText.Form.statement

    /// The schema whose name `described` leaves out.
    let schema: String?

    init(_ driver: DriverID, kind: RoutineID.Kind = .procedure) {
        self.driver = driver
        let schema: String? = switch driver {
        case .postgres: "public"
        case .mysql: "shop"
        case .sqlserver: "dbo"
        default: nil
        }
        self.schema = schema
        objects = ["orders", "items", "audit", "customers", "totals", "recent"].map {
            SchemaObject(kind: .table, name: $0, database: schema, catalog: driver == .sqlserver ? "shop" : nil)
        }
        id = RoutineID(kind: kind, name: "p", database: schema, table: kind == .trigger ? TableRef(database: schema, name: "items") : nil)
        if driver == .postgres, kind != .trigger { facts.language = "plpgsql" }
    }

    var scanner: RoutineScanner {
        RoutineScanner(
            driver: driver, names: TableNames(objects, kinds: [.table, .view], driver: driver, database: "shop"),
            routines: RoutineNames(routines), home: nil
        )
    }

    func scan(_ text: String) -> RoutineUses { scanner.scan(text, of: id, facts: facts, form: form) }

    /// The whole statement around `body`, as the server gives it.
    func statement(_ body: String) -> String {
        switch driver {
        case .postgres:
            "CREATE OR REPLACE PROCEDURE public.p(p_id integer)\n LANGUAGE \(facts.language ?? "plpgsql")\nAS $procedure$ BEGIN \(body) END $procedure$\n"
        case .mysql: "CREATE PROCEDURE `p`(IN p_id int)\n    READS SQL DATA\nBEGIN \(body) END"
        case .sqlserver: "CREATE PROCEDURE dbo.p @id int = 0 AS BEGIN \(body) END"
        default: "CREATE TRIGGER p AFTER INSERT ON items BEGIN \(body) END"
        }
    }

    func uses(_ body: String) -> [String] { described(scan(statement(body))) }

    /// `?` stands before a name that is not found, `~` before a temporary one
    /// and `@` before one of another database.
    func described(_ uses: RoutineUses) -> [String] {
        func name(_ table: TableRef) -> String { table.database == schema ? table.name : "\(table.database ?? "")." + table.name }
        return uses.uses.map { use in
            let target = switch use.target {
            case .object(let table): name(table)
            case .oneOf(let tables): tables.map(name).sorted().joined(separator: "|")
            case .routine(let routine): routine.name
            case .notFound(let name): "?" + name
            case .temporary(let name): "~" + name
            case .elsewhere(let name): "@" + name
            }
            return "\(use.action.rawValue) \(target)"
        }
    }
}

@Suite("Tables and calls in the text of a routine")
struct RoutineScannerTests {
    private static let servers: [DriverID] = [.postgres, .mysql, .sqlserver]

    private func expect(
        _ driver: DriverID, _ body: String, _ expected: [String], gaps: [RoutineGap] = [], sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let routine = ScannedRoutine(driver, kind: driver == .sqlite || driver == .libsql ? .trigger : .procedure)
        let found = routine.scan(routine.statement(body))
        #expect(routine.described(found) == expected, sourceLocation: sourceLocation)
        #expect(found.gaps == gaps, sourceLocation: sourceLocation)
    }

    // MARK: What is no table

    /// There is a table `totals`, and none is called `n`. The scanner cannot
    /// tell that the first is not meant, so it names it and claims no more.
    @Test func aVariableAfterIntoIsNoTable() {
        for driver in [DriverID.postgres, .mysql] {
            expect(driver, "SELECT count(*), max(id) INTO n, m FROM orders;", ["reads orders"])
            expect(driver, "SELECT id FROM orders INTO n, totals;", ["reads orders", "named totals"])
            expect(driver, "SELECT count(*) INTO totals FROM orders, items;", ["reads orders", "reads items", "named totals"])
        }
        expect(.postgres, "INSERT INTO audit (id) VALUES (1) RETURNING id INTO STRICT n;", ["writes audit"])
        expect(.mysql, "SELECT id INTO @orders FROM items;", ["reads items"])
        expect(.sqlserver, "SELECT @n = count(*) FROM orders", ["reads orders"])
        expect(.sqlserver, "INSERT INTO @orders SELECT id FROM items", ["reads items"])
    }

    @Test func intoMakesATableWhereTheLanguageSaysSo() {
        expect(.sqlserver, "SELECT id INTO orders_2024 FROM orders", ["writes ?orders_2024", "reads orders"])
        expect(.sqlserver, "UPDATE items SET n = 1 OUTPUT inserted.id INTO audit (id) WHERE n = 0", ["writes audit", "writes items"])
        var routine = ScannedRoutine(.postgres)
        routine.facts.language = "sql"
        let text = "CREATE FUNCTION public.p() RETURNS void LANGUAGE sql AS $$ SELECT id INTO orders_2024 FROM orders $$"
        #expect(routine.described(routine.scan(text)) == ["writes ?orders_2024", "reads orders"])
    }

    @Test func aCursorIsNoTable() {
        expect(
            .mysql, "DECLARE audit CURSOR FOR SELECT id FROM orders; OPEN audit; FETCH audit INTO n; CLOSE audit;",
            ["reads orders", "named audit"])
        expect(.mysql, "DECLARE c CURSOR FOR SELECT id FROM orders; OPEN c; FETCH NEXT FROM c INTO n; CLOSE c;", ["reads orders"])
        expect(.postgres, "OPEN c FOR SELECT id FROM orders; FETCH NEXT FROM c INTO n; MOVE FORWARD 2 FROM c;", ["reads orders"])
        expect(
            .sqlserver, "DECLARE audit CURSOR FOR SELECT id FROM orders OPEN audit FETCH NEXT FROM audit INTO @n CLOSE audit",
            ["reads orders", "named audit"])
        expect(.sqlserver, "SELECT id FROM orders ORDER BY id OFFSET 0 ROWS FETCH NEXT 5 ROWS ONLY SELECT id FROM items", ["reads orders", "reads items"])
    }

    @Test func aCommonTableIsNoTable() {
        for driver in Self.servers {
            expect(
                driver, "WITH latest AS (SELECT id FROM orders) SELECT * FROM latest JOIN items i ON i.id = latest.id;",
                ["reads orders", "reads items"])
            // One with the name of a table. The next statement means the table.
            expect(driver, "WITH recent AS (SELECT id FROM orders) SELECT recent.id FROM recent;", ["reads orders"])
            expect(
                driver, "WITH recent AS (SELECT id FROM orders) SELECT * FROM recent; SELECT * FROM recent;",
                ["reads orders", "reads recent"])
            expect(
                driver, "WITH a (id) AS (SELECT id FROM orders), b AS (SELECT id FROM a) INSERT INTO audit SELECT id FROM a UNION ALL SELECT id FROM b;",
                ["reads orders", "writes audit"])
        }
    }

    /// Without RECURSIVE the name still means the table inside of the
    /// parentheses. SQL Server has no such word.
    @Test func aCommonTableCanReadTheTableOfItsName() {
        let body = "WITH orders AS (SELECT * FROM orders) SELECT * FROM orders;"
        expect(.postgres, body, ["reads orders"])
        expect(.mysql, body, ["reads orders"])
        expect(.sqlserver, body, ["named orders"])
        expect(.postgres, body.replacing("WITH", with: "WITH RECURSIVE"), ["named orders"])
    }

    @Test func theFromOfAFunctionIsNoSource() {
        for driver in Self.servers {
            expect(
                driver, "SELECT extract(year FROM recent), trim(both ' ' FROM note), substring(code FROM 2) FROM orders;",
                ["reads orders", "named recent"])
        }
        expect(.postgres, "IF a IS DISTINCT FROM b THEN DELETE FROM orders; END IF;", ["writes orders"])
        expect(.postgres, "n := count(*) FROM orders;", ["reads orders"])
        expect(.postgres, "SELECT id FROM orders o FOR UPDATE OF o, c;", ["reads orders"])
    }

    @Test func theChangedRowsAreNoTable() {
        var routine = ScannedRoutine(.sqlserver, kind: .trigger)
        routine.objects.append(SchemaObject(kind: .table, name: "inserted", database: "dbo"))
        let text = """
        CREATE TRIGGER dbo.p ON dbo.items WITH EXECUTE AS OWNER AFTER INSERT, UPDATE AS
        IF UPDATE(n) INSERT INTO audit (id) SELECT i.id FROM inserted i JOIN deleted ON deleted.id = i.id
        """
        #expect(routine.described(routine.scan(text)) == ["writes audit"])
        // Outside of a trigger it is a name like any other.
        expect(.sqlserver, "SELECT * FROM deleted", ["reads ?deleted"])
    }

    /// The name of the routine, which can be an older one after `sp_rename`,
    /// its parameters and the table of a trigger.
    @Test func theHeadOfTheStatementIsNoUse() {
        let server = ScannedRoutine(.sqlserver)
        #expect(server.scan("CREATE OR ALTER PROC [dbo].[orders] (@items int, @d date = '2024-01-01') WITH RECOMPILE AS SELECT 1").uses.isEmpty)
        #expect(server.scan("CREATE FUNCTION dbo.orders(@items AS int) RETURNS int BEGIN RETURN 1 END").uses.isEmpty)
        let mysql = ScannedRoutine(.mysql)
        #expect(mysql.scan("CREATE PROCEDURE `orders`(IN p_id int) COMMENT 'items' SELECT 1").uses.isEmpty)
        let trigger = ScannedRoutine(.mysql, kind: .trigger)
        let text = "CREATE TRIGGER p AFTER UPDATE ON items FOR EACH ROW UPDATE totals SET n = NEW.n"
        #expect(trigger.described(trigger.scan(text)) == ["writes totals"])
    }

    /// Where a table is expected, the same name means the table.
    @Test func aParameterIsNoTable() {
        func uses(_ driver: DriverID, _ text: String) -> [String] {
            let routine = ScannedRoutine(driver)
            return routine.described(routine.scan(text))
        }
        #expect(uses(.mysql, "CREATE PROCEDURE p(IN totals decimal(10, 2), INOUT `recent` int) DELETE FROM orders WHERE n > totals + recent") == ["writes orders"])
        #expect(uses(.mysql, "CREATE FUNCTION p(orders int) RETURNS int RETURN (SELECT max(id) FROM orders WHERE id < orders)") == ["reads orders"])
        #expect(uses(.mysql, "CREATE PROCEDURE p(totals int) DROP TABLE totals") == ["named totals"])
        let head = "CREATE OR REPLACE FUNCTION public.p(totals integer, VARIADIC recent integer[], items)\n RETURNS void\n LANGUAGE plpgsql"
        #expect(uses(.postgres, head + "\nAS $function$ BEGIN DELETE FROM orders WHERE n = totals + recent[1]; END; $function$") == ["writes orders", "named items"])
    }

    // MARK: Writing

    @Test func theTableOfAnAliasIsWritten() {
        let both = ["reads orders", "reads items", "writes orders"]
        expect(.sqlserver, "UPDATE o SET n = 0 FROM orders o JOIN items AS i ON i.id = o.id", both)
        expect(.sqlserver, "DELETE TOP (10) o FROM orders o, items i WHERE i.id = o.id", both)
        expect(.mysql, "DELETE o FROM orders o JOIN items i ON i.id = o.id;", both)
        expect(.mysql, "DELETE FROM o USING orders o JOIN items i USING (id);", both)
        expect(.postgres, "UPDATE orders o SET n = i.n FROM items i WHERE i.id = o.id;", ["writes orders", "reads items"])
        expect(.postgres, "DELETE FROM ONLY orders o USING items i WHERE i.id = o.id;", ["writes orders", "reads items"])
        // PostgreSQL takes no alias there.
        expect(.postgres, "UPDATE o SET n = 0 FROM orders o;", ["writes ?o", "reads orders"])
    }

    @Test func setTellsWhichOfTheJoinedTablesIsWritten() {
        expect(.mysql, "UPDATE LOW_PRIORITY orders SET n = 1, m = 2 WHERE id = 3;", ["writes orders"])
        expect(
            .mysql, "UPDATE orders o JOIN items i ON i.id = o.id SET i.n = o.n, m = 2;",
            ["reads items", "reads orders", "uses orders", "uses items", "writes items"])
        expect(.mysql, "UPDATE orders o, items SET items.n = o.n;", ["reads items", "reads orders", "writes items"])
    }

    /// The rows go to the table that the result is made of, through as many
    /// results as there are.
    @Test func aWriteThroughAResultReachesItsTable() {
        for body in [
            "WITH c AS (SELECT *, row_number() OVER (ORDER BY id) AS n FROM orders) DELETE FROM c WHERE n > 1",
            "DELETE x FROM (SELECT *, row_number() OVER (ORDER BY id) AS n FROM orders) x WHERE n > 1",
            "WITH a AS (SELECT * FROM orders), b AS (SELECT * FROM a WHERE n > 1) DELETE FROM b",
            "WITH a AS (SELECT * FROM orders) DELETE x FROM (SELECT * FROM a) x",
            "WITH a AS (SELECT * FROM orders) UPDATE y SET n = 1 FROM a AS y",
            "WITH a AS ((SELECT * FROM orders)) DELETE FROM a",
            "WITH a AS (SELECT * FROM orders UNION ALL SELECT * FROM dbo.orders) DELETE FROM a",
        ] { expect(.sqlserver, body, ["reads orders", "writes orders"]) }
        // The table of a condition is not written.
        expect(
            .sqlserver, "WITH c AS (SELECT * FROM orders WHERE id IN (SELECT id FROM items)) DELETE FROM c",
            ["reads orders", "reads items", "writes orders"])
        expect(.sqlserver, "WITH c AS (SELECT * FROM @rows) DELETE FROM c", [])
    }

    /// Which of several tables gets the rows depends on the columns, which are
    /// not known.
    @Test func aWriteThroughAJoinUsesEachTable() {
        let uses = ["reads orders", "reads items", "uses orders", "uses items"]
        expect(.sqlserver, "WITH c AS (SELECT o.n FROM orders o JOIN items i ON i.id = o.id) UPDATE c SET n = 1", uses)
        expect(.sqlserver, "WITH a AS (SELECT * FROM orders), c AS (SELECT * FROM a, items) UPDATE c SET n = 1", uses)
        // Either can be meant by the name.
        expect(
            .sqlserver, "WITH items AS (SELECT id FROM orders) INSERT INTO items (id) VALUES (1)",
            ["reads orders", "uses items", "uses orders"])
    }

    /// Elsewhere the target is always a table.
    @Test func aTargetWithTheNameOfACommonTableIsTheTable() {
        expect(.postgres, "WITH items AS (SELECT id FROM orders) INSERT INTO items SELECT id FROM items;", ["reads orders", "writes items"])
    }

    /// Each level reads the one before it twice, so that following every way
    /// would never end.
    @Test func resultsOfResultsAreFollowedOnce() {
        var body = "WITH c0 AS (SELECT * FROM orders, items)"
        for level in 1..<60 { body += ", c\(level) AS (SELECT * FROM c\(level - 1) a, c\(level - 1) b)" }
        body += " DELETE FROM c59"
        let routine = ScannedRoutine(.sqlserver)
        let text = routine.statement(body)
        #expect(routine.uses(body) == ["reads orders", "reads items", "uses orders", "uses items"])
        let findings = routine.scanner.findings(in: text, of: routine.id, facts: routine.facts, form: .statement)
        #expect(findings.steps <= Self.mostSteps * text.unicodeScalars.count)
    }

    @Test func anAliasInsideOfAJoinIsKnownOutside() {
        expect(
            .sqlserver, "DELETE o FROM (orders o JOIN items i ON i.id = o.id)", ["reads orders", "reads items", "writes orders"])
        expect(.sqlserver, "UPDATE o SET n = 0 FROM orders (NOLOCK) o", ["reads orders", "writes orders"])
        expect(.mysql, "UPDATE (orders o JOIN items i ON i.id = o.id) SET o.n = 1;", ["reads orders", "reads items", "writes orders"])
        expect(.sqlserver, "DELETE x FROM dbo.recent_of(1) AS x", ["calls ?dbo.recent_of"])
    }

    /// Only the tables of the list itself can be written.
    @Test func aColumnWithoutItsTableIsNotOfAQueryInTheList() {
        expect(
            .mysql, "UPDATE orders o JOIN (SELECT id, sum(n) AS s FROM items GROUP BY id) i ON i.id = o.id SET total = i.s, m = 1;",
            ["reads items", "reads orders", "writes orders"])
    }

    @Test func aMergeReadsAndWrites() {
        for driver in [DriverID.postgres, .sqlserver] {
            expect(
                driver, """
                MERGE INTO orders AS o USING items AS i ON o.id = i.id WHEN MATCHED AND i.n = 0 THEN DELETE
                WHEN MATCHED THEN UPDATE SET n = CASE WHEN i.n > 1 THEN i.n ELSE 1 END WHEN NOT MATCHED THEN INSERT (id) VALUES (i.id);
                """, ["writes orders", "reads items"])
        }
        expect(
            .sqlserver, "MERGE TOP (5) orders WITH (HOLDLOCK) AS o USING (SELECT id FROM items) i ON o.id = i.id WHEN MATCHED THEN DELETE;",
            ["writes orders", "reads items"])
    }

    @Test func everyStatementThatWritesIsFound() {
        for driver in Self.servers {
            expect(driver, "INSERT INTO orders (id) VALUES (1); TRUNCATE TABLE items;", ["writes orders", "writes items"])
        }
        expect(.postgres, "INSERT INTO orders (id) VALUES (1) ON CONFLICT (id) DO UPDATE SET n = 1;", ["writes orders"])
        expect(.postgres, "TRUNCATE orders, ONLY items; COPY audit (id) FROM '/tmp/x'; COPY recent TO '/tmp/y';", [
            "writes orders", "writes items", "writes audit", "reads recent",
        ])
        expect(.mysql, "REPLACE INTO orders VALUES (1); INSERT IGNORE items SET id = 1 ON DUPLICATE KEY UPDATE n = 2;", ["writes orders", "writes items"])
        expect(.sqlserver, "INSERT orders (id) VALUES (1) SET NOCOUNT ON DELETE items WHERE id = 1", ["writes orders", "writes items"])
        expect(
            .sqlserver, "IF @id = 1 INSERT audit EXEC dbo.x ELSE UPDATE TOP (1) orders WITH (ROWLOCK) SET n = 1",
            ["writes audit", "writes orders", "calls ?dbo.x"])
        // It is neither read nor written.
        expect(.postgres, "CREATE TABLE audit (id int REFERENCES orders (id));", ["uses audit", "named orders"])
    }

    @Test func functionsWithTheNameOfAStatementAreNone() {
        expect(.mysql, "SELECT replace(note, 'a', 'b'), insert(note, 1, 2, 'x'), truncate(n, 2), if(n > 1, 2, 3) FROM orders;", ["reads orders"])
        expect(.sqlserver, "SELECT CASE WHEN n = 1 THEN 1 ELSE 2 END, m FROM orders o INNER LOOP JOIN items i ON i.id = o.id", ["reads orders", "reads items"])
    }

    // MARK: Temporary tables

    /// The rest of the routine means the temporary table by the name.
    @Test func aTemporaryTableIsApart() {
        expect(
            .postgres, "SELECT * FROM orders; CREATE TEMP TABLE orders (id int); DELETE FROM orders; SELECT * FROM items WHERE id = orders.id;",
            ["reads orders", "uses ~orders", "writes ~orders", "reads items"])
        expect(
            .postgres, "CREATE TEMP TABLE IF NOT EXISTS orders AS SELECT * FROM items; DELETE FROM orders; DELETE FROM public.orders;",
            ["uses ~orders", "reads items", "writes ~orders", "writes orders"])
        expect(
            .mysql, "CREATE TEMPORARY TABLE shop.orders (id int); INSERT INTO orders VALUES (1); DROP TEMPORARY TABLE orders; DELETE FROM orders;",
            ["uses ~orders", "writes ~orders", "writes orders"])
        expect(
            .sqlserver, "SELECT id INTO #orders FROM items; DELETE FROM #orders; SELECT * FROM tempdb..#orders; DROP TABLE #orders",
            ["writes ~#orders", "reads items", "reads ~#orders"])
    }

    // MARK: Names

    @Test func aTableTheScannerDoesNotPlaceIsStillNamed() {
        for driver in Self.servers {
            expect(driver, "DROP TABLE audit;", ["named audit"])
            expect(driver, "SELECT id FROM items; ANALYZE \(ScannedRoutine(driver).schema ?? "").audit;", ["reads items", "named audit"])
        }
        expect(.postgres, "LOCK TABLE audit IN EXCLUSIVE MODE;", ["named audit"])
        // The table is found, so its name says nothing more.
        expect(.postgres, "SELECT orders.id FROM orders; LOCK TABLE orders;", ["reads orders"])
    }

    @Test func aNameThatIsNotKnownIsGivenAsWritten() {
        for driver in Self.servers {
            expect(driver, "SELECT * FROM staging;", ["reads ?staging"])
        }
        expect(.mysql, "DELETE FROM crm.orders;", ["writes @crm.orders"])
        expect(.sqlserver, "SELECT * FROM shop.dbo.orders, shop..items, crm.dbo.orders, srv.shop.dbo.orders, crm..orders", [
            "reads orders", "reads items", "reads @crm.dbo.orders", "reads @srv.shop.dbo.orders", "reads @crm..orders",
        ])
    }

    /// They are not in the list, and nothing is missing.
    @Test func whatTheServerHasItselfIsLeftOut() {
        expect(.mysql, "INSERT INTO items (id) SELECT 1 FROM DUAL WHERE NOT EXISTS (SELECT 1 FROM orders);", ["writes items", "reads orders"])
        expect(.mysql, "SELECT * FROM information_schema.tables, mysql.user; CALL sys.ps_setup_save(1);", [])
        expect(.postgres, "SELECT * FROM pg_class, pg_catalog.pg_proc, information_schema.columns;", [])
        expect(.postgres, #"SELECT * FROM "PG_CLASS";"#, ["reads ?PG_CLASS"])
        expect(.sqlserver, "SELECT * FROM sys.objects, INFORMATION_SCHEMA.TABLES, crm.sys.tables", [])
        expect(.sqlserver, "EXEC sp_getapplock 'x', 'Exclusive' EXEC @status = sys.sp_rename 'a', 'b' EXEC crm.sys.sp_who", [])
        expect(.sqlserver, "EXEC close_month EXEC dbo.sp_close_month", ["calls ?close_month", "calls ?dbo.sp_close_month"])
        var routine = ScannedRoutine(.sqlserver)
        routine.routines = [RoutineID(kind: .procedure, name: "sp_close", database: "dbo"), RoutineID(kind: .procedure, name: "sp_open", database: "sales")]
        #expect(routine.uses("EXEC sp_close EXEC sp_open") == ["calls sp_close", "calls ?sp_open"])
    }

    /// Only SQL Server reserves the words that begin its statements.
    @Test func aTableCanHaveTheNameOfAStatementOfSQLServer() {
        expect(.postgres, "SELECT * FROM backup; DELETE FROM orders USING save;", ["reads ?backup", "writes orders", "reads ?save"])
    }

    @Test func oneNameInTwoSpellingsIsOneTable() {
        expect(
            .sqlserver, "SELECT id INTO #Work FROM items; SELECT * FROM #work; SELECT * FROM Staging, STAGING, crm.dbo.a, CRM.dbo.A",
            ["writes ~#Work", "reads items", "reads ~#Work", "reads ?Staging", "reads @crm.dbo.a"])
        expect(.postgres, #"SELECT * FROM staging, STAGING, "Staging";"#, ["reads ?staging", "reads ?Staging"])
    }

    @Test func aTableCarriesNoCatalog() {
        let routine = ScannedRoutine(.sqlserver)
        let found = routine.scan("CREATE PROCEDURE dbo.p AS DELETE orders")
        #expect(found.uses == [RoutineUse(target: .object(TableRef(database: "dbo", name: "orders")), action: .writes, basis: .text)])
    }

    @Test func twoSchemasWithOneNameAreBothGiven() {
        var routine = ScannedRoutine(.postgres)
        routine.objects.append(SchemaObject(kind: .table, name: "orders", database: "sales", catalog: "shop"))
        let text = routine.statement("DELETE FROM orders; SELECT * FROM sales.orders;")
        let found = routine.scan(text)
        #expect(routine.described(found) == ["writes orders|sales.orders", "reads sales.orders"])
        #expect(found.gaps == [.dependsOnCaller("orders")])
        #expect(found.uses.first?.target == .oneOf([TableRef(database: "public", name: "orders"), TableRef(database: "sales", name: "orders")]))
        // The function decides it for every caller.
        routine.facts.settings = ["search_path=sales, public"]
        #expect(routine.described(routine.scan(text)) == ["writes sales.orders", "reads sales.orders"])
        #expect(routine.scan(text).isReadInFull)
        routine.facts.settings = [#"search_path="$user", public"#]
        #expect(!routine.scan(text).isReadInFull)
        routine.facts.settings = [#"search_path="""#]
        #expect(routine.described(routine.scan(text)) == ["writes ?orders", "reads sales.orders"])
    }

    @Test func aNameWithoutSchemaIsOfTheRoutinesDatabase() {
        var routine = ScannedRoutine(.mysql)
        routine.objects.append(SchemaObject(kind: .table, name: "orders", database: "archive"))
        let text = routine.statement("DELETE FROM orders;")
        #expect(routine.described(routine.scan(text)) == ["writes orders"])
        routine.id = RoutineID(kind: .procedure, name: "p", database: "archive")
        #expect(routine.described(routine.scan(text)) == ["writes archive.orders"])
        routine.id = RoutineID(kind: .procedure, name: "p", database: "hr")
        #expect(routine.described(routine.scan(text)) == ["writes ?orders"])

        var server = ScannedRoutine(.sqlserver)
        server.objects.append(SchemaObject(kind: .table, name: "orders", database: "sales"))
        server.id = RoutineID(kind: .procedure, name: "p", database: "sales")
        #expect(server.described(server.scan(server.statement("DELETE orders DELETE items"))) == ["writes sales.orders", "writes items"])
    }

    @Test func everyWayOfQuotingIsRead() {
        for name in [#""orders""#, #""public"."orders""#, #"public . "orders""#, #"U&"orders""#, "ORDERS"] {
            expect(.postgres, "DELETE FROM \(name);", ["writes orders"])
        }
        expect(.postgres, #"DELETE FROM "ORDERS";"#, ["writes ?ORDERS"])
        for name in ["`orders`", "`shop`.`orders`", "shop.`orders`"] { expect(.mysql, "DELETE FROM \(name);", ["writes orders"]) }
        for name in ["[orders]", "[dbo].[orders]", #""dbo"."orders""#, "[shop]..[orders]"] { expect(.sqlserver, "DELETE FROM \(name)", ["writes orders"]) }
        for driver in [DriverID.sqlite, .libsql] {
            for name in [#""orders""#, "`orders`", "[orders]", "'orders'"] {
                expect(driver, "DELETE FROM \(name); INSERT INTO audit SELECT id FROM \(name);", ["writes orders", "writes audit", "reads orders"])
            }
        }
        var routine = ScannedRoutine(.mysql)
        routine.facts.settings = ["sql_mode=ANSI_QUOTES,NO_BACKSLASH_ESCAPES"]
        #expect(routine.uses(#"DELETE FROM "orders" WHERE note = 'a\'; DELETE FROM items;"#) == ["writes orders", "writes items"])
    }

    @Test func aCallIsFound() {
        for driver in Self.servers {
            var routine = ScannedRoutine(driver)
            let schema = routine.schema
            let suffix = driver == .postgres ? "(p_day date)" : ""
            routine.routines = [
                RoutineID(kind: .procedure, name: "close_month" + suffix, database: schema),
                RoutineID(kind: .function, name: "total_of" + suffix, database: schema),
                RoutineID(kind: .trigger, name: "count", database: schema),
            ]
            let call = driver == .sqlserver ? "EXEC @status = dbo.close_month 1" : "CALL close_month(1)"
            let found = routine.scan(routine.statement("\(call); SELECT total_of(id), count(*) FROM orders;"))
            #expect(routine.described(found) == ["reads orders", "calls close_month\(suffix)", "calls total_of\(suffix)"])
            #expect(found.isReadInFull)
        }
        expect(.mysql, "CALL close_month(1);", ["calls ?close_month"])
        var routine = ScannedRoutine(.postgres)
        routine.routines = ["total_of(integer)", "total_of(text)"].map { RoutineID(kind: .function, name: $0, database: "public") }
        #expect(routine.uses("PERFORM total_of(1);") == ["named total_of(integer)", "named total_of(text)"])
        // `format` is a function of the server too.
        routine.routines = [RoutineID(kind: .function, name: "format(text)", database: "audit")]
        #expect(routine.uses("PERFORM format('x');") == ["named format(text)"])
        #expect(routine.uses("PERFORM audit.format('x');") == ["calls format(text)"])
    }

    // MARK: Other texts

    @Test func aBodyInAnotherLanguageIsNotScanned() {
        var routine = ScannedRoutine(.postgres)
        let text = "CREATE FUNCTION public.p() RETURNS void LANGUAGE plpython3u AS $$ plpy.execute('DELETE FROM orders') $$"
        routine.facts.language = "plpython3u"
        #expect(routine.scan(text) == RoutineUses(uses: [], gaps: [.otherLanguage("plpython3u")]))
        routine.facts.language = nil
        #expect(routine.scan(text) == RoutineUses(uses: [], gaps: [.otherLanguage("plpython3u")]))
    }

    @Test func aBodyWithoutQuotesIsRead() {
        var routine = ScannedRoutine(.postgres)
        routine.facts.language = "sql"
        let atomic = "CREATE PROCEDURE public.p() LANGUAGE sql BEGIN ATOMIC INSERT INTO audit SELECT id FROM orders; DELETE FROM items; END"
        let found = routine.scan(atomic)
        #expect(routine.described(found) == ["writes audit", "reads orders", "writes items"])
        #expect(found.isReadInFull)
        routine.form = .body
        #expect(routine.described(routine.scan("DELETE FROM orders")) == ["writes orders"])
        for block in ["$x$ BEGIN DELETE FROM orders; END $x$", "LANGUAGE plpgsql $x$ BEGIN DELETE FROM orders; END $x$"] {
            expect(.postgres, "DO \(block); DELETE FROM items;", ["writes orders", "writes items"])
        }
    }

    @Test func aFunctionWithoutABodyHasAGap() {
        var routine = ScannedRoutine(.postgres)
        routine.facts.language = "sql"
        let head = "CREATE FUNCTION public.p() RETURNS bigint LANGUAGE sql"
        #expect(routine.scan(head) == RoutineUses(uses: [], gaps: [.notGiven]))
        for text in [head + " RETURN (SELECT count(*) FROM orders)", "CREATE FUNCTION p() RETURNS bigint AS 'SELECT count(*) FROM orders' LANGUAGE sql"] {
            let found = routine.scan(text)
            #expect(routine.described(found) == ["reads orders"])
            #expect(found.isReadInFull)
        }
    }

    /// The statement that is cut is still read, and so are the names in the
    /// text that does not end.
    @Test func aTextThatEndsInTheMiddleHasAGap() {
        for driver in Self.servers + [.sqlite, .libsql] {
            let routine = ScannedRoutine(driver, kind: driver == .sqlite || driver == .libsql ? .trigger : .procedure)
            let whole = routine.statement("DELETE FROM orders WHERE note = 'x' OR note = 'near audit now';")
            let cut = whole.prefix { $0 != ";" }.dropLast(5)
            let found = routine.scan(String(cut))
            #expect(routine.described(found) == ["writes orders", "named audit"], "\(driver)")
            #expect(found.gaps == [.notGiven], "\(driver)")
            #expect(routine.scan(whole).isReadInFull, "\(driver)")
        }
        let server = ScannedRoutine(.sqlserver)
        #expect(server.scan("CREATE PROCEDURE dbo.p AS BEGIN DELETE FROM orders").gaps == [.notGiven])
        #expect(server.scan("CREATE PROCEDURE dbo.p AS SELECT * FROM orders WHERE (id = 1").gaps == [.notGiven])
        #expect(server.scan("CREATE PROCEDURE dbo.p AS SELECT * FROM orders /* and").gaps == [.notGiven])
    }

    @Test func blocksThatCloseLeaveNoGap() {
        expect(.postgres, "IF a THEN LOOP EXIT; END LOOP; ELSE CASE a WHEN 1 THEN n := 1; ELSE n := CASE WHEN b THEN 1 END; END CASE; END IF;", [])
        expect(.mysql, "l: WHILE n > 0 DO BEGIN SET n = n - 1; END; END WHILE l; REPEAT SET n = repeat('a', 2); UNTIL n END REPEAT;", [])
        expect(.sqlserver, "BEGIN TRY BEGIN TRAN; DELETE orders; COMMIT END TRY BEGIN CATCH ROLLBACK END CATCH IF @id = 1 BEGIN PRINT 'x' END", ["writes orders"])
    }

    @Test func anEmptyTextUsesNothing() {
        #expect(ScannedRoutine(.mysql).scan("") == RoutineUses(uses: [], gaps: []))
    }

    // MARK: SQLite

    @Test func aTriggerThatDeletesIsAWriter() {
        for driver in [DriverID.sqlite, .libsql] {
            var routine = ScannedRoutine(driver, kind: .trigger)
            routine.id = RoutineID(kind: .trigger, name: "g", table: TableRef(name: "orders"))
            let found = routine.scan("""
            CREATE TRIGGER g AFTER DELETE ON orders BEGIN
              DELETE FROM items WHERE order_id = OLD.id;
              INSERT INTO audit (id) SELECT id FROM customers WHERE id IN recent;
              INSERT INTO audit (id) VALUES (1) ON CONFLICT (id) DO UPDATE SET n = 1;
              UPDATE totals SET n = (SELECT count(*) FROM orders);
            END
            """)
            #expect(routine.described(found) == [
                "writes items", "writes audit", "writes totals", "reads customers", "reads recent", "reads orders",
            ])
            #expect(found.isReadInFull)
        }
    }

    // MARK: Cost

    struct LongText: Sendable, CustomTestStringConvertible {
        let driver: DriverID
        /// Repeated until the text is long enough.
        let piece: String
        var start = ""
        var testDescription: String { "\(driver.rawValue): \(start)\(piece)" }

        func text(of length: Int) -> String { start + String(repeating: piece, count: length / piece.unicodeScalars.count + 1) }
    }

    private static let shapes: [LongText] = [
        // Quotes and comments that never close.
        LongText(driver: .mysql, piece: "orders ", start: "DELETE FROM items WHERE a = '"),
        LongText(driver: .sqlserver, piece: "[a "),
        LongText(driver: .postgres, piece: "/* "),
        LongText(driver: .postgres, piece: "'a ' "),
        LongText(driver: .postgres, piece: "EXECUTE 'a b'; "),
        LongText(driver: .postgres, piece: "$a$ $b$ "),
        LongText(driver: .mysql, piece: "/*!50001 "),
        // Names and parentheses.
        LongText(driver: .sqlserver, piece: "a."),
        LongText(driver: .sqlserver, piece: "."),
        LongText(driver: .postgres, piece: "("),
        LongText(driver: .sqlite, piece: "f(a, ", start: "SELECT "),
        LongText(driver: .postgres, piece: "orders, ", start: "SELECT * FROM "),
        // Statements in one another.
        LongText(driver: .sqlserver, piece: "WITH a AS ("),
        LongText(driver: .sqlserver, piece: "DELETE x FROM (SELECT * FROM orders, "),
        LongText(driver: .sqlserver, piece: "(orders o JOIN ", start: "DELETE o FROM "),
        LongText(driver: .sqlserver, piece: "a, ", start: "WITH a AS (SELECT * FROM orders, items) DELETE x FROM (SELECT * FROM "),
        LongText(driver: .postgres, piece: "dblink('a b', "),
        LongText(driver: .mysql, piece: "a = 1, o.b = 2, ", start: "UPDATE orders o, items SET "),
        LongText(driver: .postgres, piece: "BEGIN CASE END "),
        // The writes of SQLite come from a reading of their own.
        LongText(driver: .sqlite, piece: "BEGIN ", start: "CREATE TRIGGER g AFTER UPDATE OF a "),
        LongText(driver: .sqlite, piece: "SET a = (", start: "CREATE TRIGGER g AFTER INSERT ON items BEGIN UPDATE orders "),
        LongText(driver: .libsql, piece: "INSERT INTO orders ("),
    ]

    /// The lexer reads each character at most five times
    /// (`linearScanForEveryDriver`), and the scanner looks at a token about as
    /// often. Text in quotes is read again for each of the five levels that are
    /// opened, twice where it is run and named.
    private static let mostSteps = 100

    private func check(_ shape: LongText, length: Int) {
        let text = shape.text(of: length)
        let routine = ScannedRoutine(shape.driver, kind: shape.driver == .sqlite || shape.driver == .libsql ? .trigger : .procedure)
        let findings = routine.scanner.findings(in: text, of: routine.id, facts: routine.facts, form: .statement)
        _ = findings.result
        #expect(findings.steps <= Self.mostSteps * text.unicodeScalars.count)
    }

    /// The count does not see what is done outside of the scanner, such as the
    /// reading of the writes of SQLite. Work that grows with the square of the
    /// length would run for hours, so the limit in time finds that. One after
    /// the other, since each holds the tokens of its text.
    @Test(.serialized, .timeLimit(.minutes(5)), arguments: shapes)
    func aTextOfOneMegabyteEndsInTime(_ shape: LongText) {
        check(shape, length: 1_000_000)
    }

    @Test func theCostIsLinearForEveryEngine() {
        for shape in Self.shapes {
            for driver in Self.servers + [.sqlite, .libsql] {
                check(LongText(driver: driver, piece: shape.piece, start: shape.start), length: 5_000)
            }
        }
    }

    @Test func textsInTextsAreReadToALimit() {
        var text = "DELETE FROM orders"
        for _ in 0..<8 { text = "EXEC ('" + text.replacing("'", with: "''") + "')" }
        let routine = ScannedRoutine(.sqlserver)
        let found = routine.scan("CREATE PROCEDURE dbo.p AS " + text)
        #expect(found == RoutineUses(uses: [], gaps: [.runTimeStatement]))
    }
}
