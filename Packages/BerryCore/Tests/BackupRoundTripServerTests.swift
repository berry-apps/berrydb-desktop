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

/// A database is backed up, the file is restored into an empty database
/// through the app's own session, and the two catalogs are compared with
/// queries of this file, not with the introspector the backup reads from.
@Suite("Backup round trip", .serialized, .enabled(if: !BackupRoundTrip.servers.isEmpty))
struct BackupRoundTripServerTests {
    /// Whole tables: types, nullability, defaults, identity, generated
    /// columns, keys, constraints, indexes, comments and rows, with a table
    /// that references one written after it.
    @Test(arguments: TestServer.postgresFamily)
    func postgresTablesComeBackWhole(server: TestServer) async throws {
        try await BackupRoundTrip.run(
            .postgres, server, setup: PostgresBackupFixture.tables,
            copy: { source, target in
                _ = try await BackupRoundTrip.rows("SET datestyle = 'ISO, DMY'", on: target)
                _ = try await BackupRoundTrip.rows("SET search_path = pg_temp, public", on: target)
                return try await BackupRoundTrip.backUpAndRestore(nil, from: source, into: target)
            }
        ) { trip in
            try await trip.expectSameCatalog(PostgresBackupFixture.catalog)
            try await trip.expectSameRows([
                "SELECT id, email, note, score, joined::text FROM customers ORDER BY id",
                "SELECT id, customer_id, code, qty, doubled, tags::text, waits::text, payload::text, day, raw, ratio::text FROM a_orders ORDER BY id",
                "SELECT \"Key\", \"odd \"\"name\" FROM \"Mixed Case\" ORDER BY 1",
            ])
            // The highest key of each table was deleted before the backup,
            // so only the position of the sequence says which is next.
            try await trip.target("INSERT INTO customers (email) VALUES ('new@example.com')")
            #expect(try await trip.target("SELECT id FROM customers WHERE email = 'new@example.com'") == [[.int(4)]])
            try await trip.target("INSERT INTO a_orders (customer_id, code, qty) VALUES (1, 'n', 1)")
            #expect(try await trip.target("SELECT max(id) FROM a_orders") == [[.int(5)]])
            // The session the restore ran on keeps no setting of the file.
            #expect(try await trip.target("SHOW search_path") == [[.text("pg_temp, public")]])
            #expect(try await trip.target("SHOW datestyle") == [[.text("ISO, DMY")]])
            #expect(try await trip.target("SHOW check_function_bodies") == [[.text("on")]])
            // Nor does it when the restore stops before the end of the file.
            #expect(try await trip.restoreUntilFailure() == 1)
            #expect(try await trip.target("SHOW search_path") == [[.text("pg_temp, public")]])
            #expect(try await trip.target("SHOW datestyle") == [[.text("ISO, DMY")]])
            #expect(try await trip.target("SHOW check_function_bodies") == [[.text("on")]])
        }
    }

    /// What the tables are made of and what is built on them: schemas,
    /// extensions, types, sequences, functions, views, partitions, policies.
    @Test(arguments: TestServer.postgresFamily)
    func postgresTypesExtensionsAndViewsComeBack(server: TestServer) async throws {
        try await BackupRoundTrip.run(.postgres, server, setup: PostgresBackupFixture.everythingElse) { trip in
            try await trip.expectSameCatalog(PostgresBackupFixture.catalog)
            try await trip.expectSameRows([
                "SELECT id, state::text, owner::text, pos::text, during::text, number, label FROM app.tickets ORDER BY id",
                "SELECT * FROM app.a_totals ORDER BY 1",
                "SELECT tableoid::regclass::text, at, v FROM app.events ORDER BY at",
                "SELECT nextval('app.ticket_number')",
            ])
            // Every object that is left out is named.
            #expect(trip.text.contains("remote_files"))
            #expect(!trip.text.contains("hunter2"))
        }
    }

    /// The definition the app shows makes the same table.
    @Test(arguments: TestServer.postgresFamily)
    func postgresDefinitionMakesTheSameTable(server: TestServer) async throws {
        let tables = ["customers", "a_orders", "Mixed Case", "no_rows"].map { SchemaObject(kind: .table, name: $0, database: "public") }
        try await BackupRoundTrip.run(
            .postgres, server, setup: BackupRoundTrip.structure(PostgresBackupFixture.tables),
            copy: { try await BackupRoundTrip.runDefinitions(of: tables, from: $0, on: $1) }
        ) { trip in
            try await trip.expectSameCatalog(PostgresBackupFixture.catalog)
        }
    }

    /// The statements alone make the tables again, also those that reference
    /// each other or themselves, and each comes after the ones it needs.
    @Test(arguments: [
        (DriverID.postgres, TestServer.postgresFamily, "public"), (.mysql, TestServer.mysqlFamily, nil),
        (.sqlserver, TestServer.sqlServerFamily, "dbo"),
    ].flatMap { driver, servers, schema in servers.map { StructureTarget(driver: driver, server: $0, schema: schema) } })
    func structureOfTablesReferencedOnesFirst(_ target: StructureTarget) async throws {
        try await BackupRoundTrip.run(
            target.driver, target.server, setup: [
                "CREATE TABLE a_items (id int NOT NULL PRIMARY KEY, order_id int NOT NULL)",
                "CREATE TABLE b_orders (id int NOT NULL PRIMARY KEY, customer_id int NOT NULL)",
                "CREATE TABLE c_customers (id int NOT NULL PRIMARY KEY, last_order int, friend int)",
                "CREATE TABLE regions (id int NOT NULL PRIMARY KEY)",
                "ALTER TABLE a_items ADD CONSTRAINT of_order FOREIGN KEY (order_id) REFERENCES b_orders (id)",
                "ALTER TABLE b_orders ADD CONSTRAINT of_customer FOREIGN KEY (customer_id) REFERENCES c_customers (id)",
                "ALTER TABLE c_customers ADD CONSTRAINT last_order FOREIGN KEY (last_order) REFERENCES b_orders (id)",
                "ALTER TABLE c_customers ADD CONSTRAINT friend FOREIGN KEY (friend) REFERENCES c_customers (id)",
                "ALTER TABLE a_items ADD region int", "ALTER TABLE a_items ADD CONSTRAINT of_region FOREIGN KEY (region) REFERENCES regions (id)",
            ],
            copy: { source, empty in
                let schema = target.schema ?? source.config.database
                func structure(_ names: String...) async throws -> BackupService.Structure {
                    try await BackupService.structure(of: names.map { SchemaObject(kind: .table, name: $0, database: schema) }, in: source)
                }
                let part = try await structure("a_items", "b_orders", "c_customers")
                #expect(part.leftOut.count == 1 && part.leftOut.first?.name.hasSuffix("regions") == true)
                #expect(part.sql.hasPrefix("-- Not in this file: table "))

                let all = try await structure("a_items", "b_orders", "c_customers", "regions")
                #expect(all.leftOut.isEmpty)
                for statement in try StatementSplitter.split(all.sql, driver: target.driver) {
                    _ = try await BackupRoundTrip.rows(statement.sql, on: empty)
                }
                return all.sql
            }
        ) { trip in
            let places = ["c_customers", "b_orders", "a_items"].map { trip.text.range(of: "-- TABLE: \($0)\n")?.lowerBound }
            #expect(places.allSatisfy { $0 != nil } && places.compactMap { $0 } == places.compactMap { $0 }.sorted())
            let region = try #require(trip.text.range(of: "-- TABLE: regions\n")?.lowerBound)
            #expect(region < places[2] ?? region)
            let keys = "SELECT constraint_name FROM information_schema.table_constraints WHERE constraint_type = 'FOREIGN KEY'"
                + " AND table_name IN ('a_items', 'b_orders', 'c_customers') ORDER BY constraint_name"
            let own = target.driver == .mysql ? keys.replacingOccurrences(of: " AND table_name", with: " AND table_schema = DATABASE() AND table_name") : keys
            #expect(try await trip.target(own).count == 5)
        }
    }

    /// Reading for a backup sets things up on the server, which its
    /// read-only mode must not refuse.
    @Test(arguments: [(DriverID.postgres, TestServer.postgresFamily, "public"), (.mysql, TestServer.mysqlFamily, nil)].flatMap { driver, servers, schema in
        servers.map { StructureTarget(driver: driver, server: $0, schema: schema) }
    })
    func aConnectionInReadOnlyModeIsBackedUp(_ target: StructureTarget) async throws {
        let isPostgres = target.driver == .postgres
        let setup = isPostgres ? PostgresBackupFixture.tables : MySQLBackupFixture.tables
        let catalog = isPostgres ? PostgresBackupFixture.catalog : MySQLBackupFixture.catalog
        try await BackupRoundTrip.run(
            target.driver, target.server, setup: setup,
            copy: { source, empty in
                var config = source.config
                config.isReadOnly = true
                let manager = ConnectionManager()
                let mode = try await manager.open(config)
                await #expect(throws: DriverError.self) {
                    _ = try await BackupRoundTrip.rows("CREATE TABLE refused (id int)", on: mode)
                }
                let text: String
                do {
                    text = try await BackupRoundTrip.backUpAndRestore(nil, from: mode, into: empty)
                } catch {
                    await manager.close(mode.id)
                    throw error
                }
                await manager.close(mode.id)
                return text
            }
        ) { trip in
            try await trip.expectSameCatalog(catalog)
            try await trip.expectSameRows(["SELECT COUNT(*) FROM customers", "SELECT COUNT(*) FROM a_orders"])
        }
    }

    /// The two forms of `café` are one word for Swift and two tables for the
    /// server.
    @Test(arguments: [(DriverID.postgres, TestServer.postgresFamily, "public"), (.mysql, TestServer.mysqlFamily, nil)].flatMap { driver, servers, schema in
        servers.map { StructureTarget(driver: driver, server: $0, schema: schema) }
    })
    func tablesWhoseNamesOnlyLookTheSameBothComeBack(_ target: StructureTarget) async throws {
        let (one, other) = target.driver == .mysql ? ("`caf\u{E9}`", "`cafe\u{301}`") : ("\"caf\u{E9}\"", "\"cafe\u{301}\"")
        try await BackupRoundTrip.run(
            target.driver, target.server, setup: [
                "CREATE TABLE \(one) (id int NOT NULL PRIMARY KEY, a_first int)", "CREATE TABLE \(other) (id int NOT NULL PRIMARY KEY, a_second int)",
                "INSERT INTO \(one) VALUES (1, 3)", "INSERT INTO \(other) VALUES (2, 8)",
            ],
            copy: { source, empty in
                let tables = ["caf\u{E9}", "cafe\u{301}"].map { SchemaObject(kind: .table, name: $0, database: target.schema ?? source.config.database) }
                let made = try await BackupService.structure(of: tables, in: source)
                #expect(made.sql.contains("a_first") && made.sql.contains("a_second"))
                return try await BackupRoundTrip.backUpAndRestore(tables, from: source, into: empty)
            }
        ) { trip in
            let first = try await trip.target("SELECT id, a_first FROM \(one)")
            let second = try await trip.target("SELECT id, a_second FROM \(other)")
            #expect(first == [[.int(1), .int(3)]] && second == [[.int(2), .int(8)]])
        }
    }

    /// A person runs the statements in a session of their own. A setting that
    /// nothing needs would stay changed there when one of them fails.
    @Test(arguments: [
        (DriverID.postgres, TestServer.postgresFamily, "public"), (.mysql, TestServer.mysqlFamily, nil),
        (.sqlserver, TestServer.sqlServerFamily, "dbo"),
    ].flatMap { driver, servers, schema in servers.map { StructureTarget(driver: driver, server: $0, schema: schema) } })
    func structureChangesNoSettingThatItDoesNotNeed(_ target: StructureTarget) async throws {
        try await BackupRoundTrip.run(
            target.driver, target.server, setup: [
                "CREATE TABLE customers (id int NOT NULL PRIMARY KEY, name varchar(20) DEFAULT 'none')",
                "CREATE TABLE a_orders (id int NOT NULL PRIMARY KEY, customer int, placed date, CONSTRAINT of_customer FOREIGN KEY (customer) REFERENCES customers (id))",
            ],
            copy: { source, empty in
                let tables = ["a_orders", "customers"].map {
                    SchemaObject(kind: .table, name: $0, database: target.schema ?? source.config.database)
                }
                let whole = try await BackupService.structure(of: tables, in: source)
                for statement in try StatementSplitter.split(whole.sql, driver: target.driver) {
                    _ = try await BackupRoundTrip.rows(statement.sql, on: empty)
                }
                // Only MySQL and MariaDB can make a table before the one it
                // references.
                let part = try await BackupService.structure(of: [tables[0]], in: source).sql
                #expect(part.contains("SET SESSION foreign_key_checks = 0") == (target.driver == .mysql))
                #expect(part.contains("SET SESSION foreign_key_checks = @") == (target.driver == .mysql))
                #expect(!part.contains("sql_mode = '"))
                return whole.sql
            }
        ) { trip in
            #expect(!trip.text.contains("SET "))
            // PostgreSQL always says where its unqualified names are looked up.
            #expect(trip.text.contains("set_config('search_path'") == (target.driver == .postgres))
            #expect(!trip.text.contains("check_function_bodies =") && !trip.text.contains("datestyle ="))
            let orders = try await trip.target("SELECT * FROM a_orders")
            #expect(orders == [])
        }
    }

    /// The server prints a key as `REFERENCES customers (id)` and a default as
    /// `nextval('customers_id_seq')`, without the schema. A session that looks
    /// into a schema of its own first would attach both to a table of the
    /// same name there, with no error.
    @Test(arguments: TestServer.postgresFamily)
    func postgresStructureFindsItsOwnTablesOnAnotherPath(server: TestServer) async throws {
        try await BackupRoundTrip.run(
            .postgres, server, setup: [
                "CREATE TABLE customers (id serial PRIMARY KEY)",
                "CREATE TABLE a_orders (id int PRIMARY KEY, customer int, CONSTRAINT of_customer FOREIGN KEY (customer) REFERENCES customers (id))",
            ],
            copy: { source, empty in
                let tables = ["a_orders", "customers"].map { SchemaObject(kind: .table, name: $0, database: "public") }
                let made = try await BackupService.structure(of: tables, in: source).sql
                let other = [
                    "CREATE SCHEMA tenant_a", "CREATE TABLE tenant_a.customers (id int PRIMARY KEY)",
                    "CREATE SEQUENCE tenant_a.customers_id_seq", "SET search_path = tenant_a, public",
                ]
                for sql in other { _ = try await BackupRoundTrip.rows(sql, on: empty) }
                for statement in try StatementSplitter.split(made, driver: .postgres) {
                    _ = try await BackupRoundTrip.rows(statement.sql, on: empty)
                }
                return made
            }
        ) { trip in
            // By the catalog, since a name is printed as the asking session sees it.
            let parent = try await trip.target("""
                SELECT n.nspname::text FROM pg_constraint c JOIN pg_class r ON r.oid = c.confrelid
                JOIN pg_namespace n ON n.oid = r.relnamespace WHERE c.conname = 'of_customer'
                """)
            #expect(parent.map { $0.map(\.displayString) } == [["public"]])
            let counter = try await trip.target("""
                SELECT n.nspname::text FROM pg_depend d JOIN pg_attrdef a ON a.oid = d.objid
                JOIN pg_class s ON s.oid = d.refobjid AND s.relkind = 'S' JOIN pg_namespace n ON n.oid = s.relnamespace
                WHERE d.classid = 'pg_attrdef'::regclass AND a.adrelid = 'public.customers'::regclass
                """)
            #expect(counter.map { $0.map(\.displayString) } == [["public"]])
            // The session has its own path again.
            let path = try await trip.target("SHOW search_path")
            #expect(path.map { $0.map(\.displayString) } == [["tenant_a, public"]])
        }
    }

    @Test(arguments: TestServer.mysqlFamily)
    func mysqlStructureHasNoTraceOfTheRows(server: TestServer) async throws {
        try await BackupRoundTrip.run(
            .mysql, server, setup: [
                "SET SESSION sql_mode = ''",
                "CREATE TABLE counted (id int NOT NULL AUTO_INCREMENT PRIMARY KEY, day date NOT NULL DEFAULT '0000-00-00') COMMENT ') ENGINE=InnoDB AUTO_INCREMENT=5'",
                "INSERT INTO counted (day) VALUES ('2026-01-01'), ('2026-01-02')",
            ],
            copy: { source, empty in
                let tables = [("counted", source.config.database), ("elsewhere", "another")].map {
                    SchemaObject(kind: .table, name: $0, database: $1)
                }
                let made = try await BackupService.structure(of: tables, in: source).sql
                #expect(made.hasPrefix("-- Not in this file: table another.elsewhere (it is in another database"))
                #expect(!made.contains("AUTO_INCREMENT=3") && made.contains("COMMENT=') ENGINE=InnoDB AUTO_INCREMENT=5'"))
                #expect(!made.contains("foreign_key_checks = 0"))
                for statement in try StatementSplitter.split(made, driver: .mysql) {
                    _ = try await BackupRoundTrip.rows(statement.sql, on: empty)
                }
                _ = try await BackupRoundTrip.rows("DROP TABLE counted", on: empty)
                return try await BackupRoundTrip.backUpAndRestore([tables[0]], from: source, into: empty)
            }
        ) { trip in
            #expect(trip.text.contains("AUTO_INCREMENT=3"))
            let count = try await trip.target("SELECT count(*) FROM counted")
            #expect(count == [[.int(2)]])
        }
    }

    struct StructureTarget: Sendable, CustomTestStringConvertible {
        let driver: DriverID
        let server: TestServer
        let schema: String?

        var testDescription: String { server.label }
    }

    /// A table brings the types, sequences, functions and extensions it
    /// needs, and nothing else.
    @Test(arguments: TestServer.postgresFamily)
    func postgresChosenTableBringsWhatItNeeds(server: TestServer) async throws {
        let chosen = [("tickets", SchemaObjectKind.table), ("z_open", .view)].map { SchemaObject(kind: $1, name: $0, database: "app") }
        try await BackupRoundTrip.run(
            .postgres, server, setup: PostgresBackupFixture.everythingElse,
            copy: { try await BackupRoundTrip.backUpAndRestore(chosen, from: $0, into: $1) }
        ) { trip in
            try await trip.expectSameRows([
                "SELECT id, state::text, owner::text, pos::text, during::text, number, label FROM app.tickets ORDER BY id",
                "SELECT * FROM app.z_open ORDER BY id",
            ])
            #expect(!trip.text.contains("a_totals") && !trip.text.contains("events"))
            #expect(!trip.text.contains("Not in this backup"))
        }
    }

    /// The list of objects shows the members of an extension and the
    /// constructors of a range type, too. They come back with the extension
    /// and the type, and none of them is called missing.
    @Test(arguments: TestServer.postgresFamily)
    func postgresAllButOneObjectComeBack(server: TestServer) async throws {
        try await BackupRoundTrip.run(
            .postgres, server, setup: PostgresBackupFixture.everythingElse,
            copy: { source, target in
                let all = try await SchemaCatalog(session: source).objects()
                let chosen = all.filter { $0.name != "first_ticket()" }
                #expect(chosen.count == all.count - 1)
                return try await BackupRoundTrip.backUpAndRestore(chosen, from: source, into: target)
            }
        ) { trip in
            #expect(!trip.text.contains("first_ticket") && !trip.text.contains("Not in this backup"))
            for part in PostgresBackupFixture.catalog where ["extensions", "triggers", "rules", "statistics", "types"].contains(part.part) {
                try await trip.expectSameCatalog([part])
            }
        }
    }

    @Test(arguments: TestServer.postgresFamily)
    func postgresChosenTriggerBringsItsFunction(server: TestServer) async throws {
        let chosen = [("tickets", SchemaObjectKind.table), ("touch_ticket", .trigger)].map { SchemaObject(kind: $1, name: $0, database: "app") }
        try await BackupRoundTrip.run(
            .postgres, server, setup: PostgresBackupFixture.everythingElse,
            copy: { try await BackupRoundTrip.backUpAndRestore(chosen, from: $0, into: $1) }
        ) { trip in
            #expect(!trip.text.contains("Not in this backup"))
            try await trip.expectSameRows(["SELECT pg_get_triggerdef(oid) FROM pg_trigger WHERE NOT tgisinternal"])
        }
    }

    /// The catalog lists what a composite type needs under the relation
    /// behind the type.
    @Test(arguments: TestServer.postgresFamily)
    func postgresCompositeTypeBringsItsExtension(server: TestServer) async throws {
        let chosen = [SchemaObject(kind: .table, name: "paired", database: "public")]
        try await BackupRoundTrip.run(
            .postgres, server, setup: [
                "CREATE EXTENSION citext", "CREATE TYPE pair AS (name citext, n integer)",
                "CREATE TABLE paired (p pair)", "INSERT INTO paired VALUES (ROW('An', 1))",
            ],
            copy: { try await BackupRoundTrip.backUpAndRestore(chosen, from: $0, into: $1) }
        ) { trip in
            try await trip.expectSameRows(["SELECT p::text FROM paired"])
        }
    }

    /// A user who may read the tables and not their sequences still gets a
    /// backup, which says that the positions are missing.
    @Test(arguments: TestServer.postgresFamily)
    func postgresUnreadableSequenceIsNamed(server: TestServer) async throws {
        let role = "berry_reader_\(UUID().uuidString.prefix(8).lowercased())"
        try await BackupRoundTrip.run(
            .postgres, server, setup: ["CREATE TABLE notes (id serial PRIMARY KEY, v text)", "INSERT INTO notes (v) VALUES ('a'), ('b')"],
            copy: { source, target in
                for sql in ["CREATE ROLE \(role)", "GRANT SELECT ON ALL TABLES IN SCHEMA public TO \(role)", "SET ROLE \(role)"] {
                    _ = try await BackupRoundTrip.rows(sql, on: source)
                }
                let copied: Result<String, any Error>
                do { copied = .success(try await BackupRoundTrip.backUpAndRestore(nil, from: source, into: target)) } catch { copied = .failure(error) }
                for sql in ["RESET ROLE", "DROP OWNED BY \(role)", "DROP ROLE \(role)"] {
                    _ = try await BackupRoundTrip.rows(sql, on: source)
                }
                return try copied.get()
            }
        ) { trip in
            #expect(trip.text.contains("-- Not in this backup: position of the sequence public.notes_id_seq ("))
            try await trip.expectSameRows(["SELECT id, v FROM notes ORDER BY id"])
        }
    }

    /// MySQL and MariaDB answer SHOW CREATE TABLE with the whole table, so
    /// they are the control.
    @Test(arguments: TestServer.mysqlFamily)
    func mysqlTablesComeBackWhole(server: TestServer) async throws {
        try await BackupRoundTrip.run(.mysql, server, setup: MySQLBackupFixture.tables) { trip in
            try await trip.expectSameCatalog(MySQLBackupFixture.catalog)
            try await trip.expectSameRows([
                "SELECT * FROM customers ORDER BY id",
                "SELECT * FROM a_orders ORDER BY id",
                "SELECT * FROM a_report ORDER BY id",
                "SELECT id, CAST(at AS CHAR), HEX(bits), made, CAST(doc AS CHAR), HEX(raw), CAST(moment AS CHAR), state, hidden, CAST(stamp AS CHAR), CAST(day AS CHAR), ratio, small, ST_AsText(shape), flags, HEX(bin) FROM kinds",
            ])
            try await trip.target("INSERT INTO a_orders (customer_id, code) VALUES (1, 'new')")
            #expect(try await trip.target("SELECT id FROM a_orders WHERE code = 'new'") == [[.int(8)]])
            #expect(try await trip.target("SELECT @@FOREIGN_KEY_CHECKS, @@SQL_MODE")
                == trip.source("SELECT @@FOREIGN_KEY_CHECKS, @@SQL_MODE"))
            // Nor does it when the restore stops before the end of the file.
            #expect(try await trip.restoreUntilFailure() == 1)
            #expect(try await trip.target("SELECT @@FOREIGN_KEY_CHECKS, @@SQL_MODE")
                == trip.source("SELECT @@FOREIGN_KEY_CHECKS, @@SQL_MODE"))
            // Nothing of the restore reached the database that was read.
            #expect(try await trip.source("SELECT COUNT(*) FROM a_orders") == [[.int(2)]])
        }
    }

    /// A mode can keep the engine, AUTO_INCREMENT or the rights of a view out
    /// of SHOW CREATE. A backup has a connection of its own, where such a
    /// mode is taken out, also when it is the server's default.
    @Test(arguments: TestServer.mysqlFamily)
    func aModeThatHidesDefinitionsLosesNothing(server: TestServer) async throws {
        let setup = MySQLBackupFixture.tables + ["CREATE SQL SECURITY INVOKER VIEW asker AS SELECT id FROM customers"]
        try await BackupRoundTrip.run(.mysql, server, setup: setup, copy: { source, target in
            let own = try await BackupConnection.open(for: source, driverType: { _ in MySQLInANSIDriver.self })
            do {
                let mode = try await BackupRoundTrip.rows("SELECT @@SESSION.sql_mode", on: own.session).first?.first?.displayString
                #expect(mode?.contains("ANSI") == false && mode?.contains("STRICT_ALL_TABLES") == true, "\(mode ?? "")")
                let text = try await BackupRoundTrip.backUpAndRestore(nil, from: own.session, into: target)
                await BackupConnection.end(own.session).value
                return text
            } catch {
                await BackupConnection.end(own.session).value
                throw error
            }
        }) { trip in
            #expect(trip.text.contains("CREATE TABLE `customers`") && !trip.text.contains("ANSI_QUOTES"))
            try await trip.expectSameCatalog(MySQLBackupFixture.catalog)
            try await trip.expectSameRows([
                "SELECT * FROM customers ORDER BY id", "SELECT * FROM a_orders ORDER BY id",
                "SELECT TABLE_NAME, SECURITY_TYPE, DEFINER FROM information_schema.VIEWS WHERE TABLE_SCHEMA = DATABASE() ORDER BY TABLE_NAME",
            ])
        }
    }

    /// The session of a person keeps its mode. MariaDB reads a definition in
    /// another one for the statement; MySQL cannot, and there is no backup
    /// on that connection rather than one of other tables.
    @Test(arguments: TestServer.mysqlFamily)
    func theSessionOfAPersonKeepsTheModeThatHides(server: TestServer) async throws {
        try await BackupRoundTrip.run(.mysql, server, setup: MySQLBackupFixture.tables, copy: { source, target in
            let version = try await BackupRoundTrip.rows("SELECT VERSION()", on: source).first?.first?.displayString
            let own = try await BackupRoundTrip.rows("SELECT @@SESSION.sql_mode", on: source).first?.first?.displayString ?? ""
            if version?.contains("MariaDB") == true {
                _ = try await BackupRoundTrip.rows("SET SESSION sql_mode = 'ORACLE'", on: source)
            } else {
                _ = try await BackupRoundTrip.rows("SET SESSION sql_mode = 'ANSI'", on: source)
                await #expect(throws: DriverError.self) {
                    try await BackupRoundTrip.backUpAndRestore(nil, from: source, into: target)
                }
                // It hides nothing, and the file has to say how names are quoted.
                _ = try await BackupRoundTrip.rows("SET SESSION sql_mode = 'ANSI_QUOTES'", on: source)
            }
            let mode = try await BackupRoundTrip.rows("SELECT @@SESSION.sql_mode", on: source)
            let text = try await BackupRoundTrip.backUpAndRestore(nil, from: source, into: target)
            #expect(try await BackupRoundTrip.rows("SELECT @@SESSION.sql_mode", on: source) == mode)
            _ = try await BackupRoundTrip.rows("SET SESSION sql_mode = '\(own)'", on: source)
            return text
        }) { trip in
            try await trip.expectSameCatalog(MySQLBackupFixture.catalog)
            try await trip.expectSameRows(["SELECT * FROM customers ORDER BY id", "SELECT * FROM a_orders ORDER BY id"])
        }
    }

    private static let moments: [String] = {
        let columns = "id int NOT NULL PRIMARY KEY, at timestamp(3) NULL, since timestamp NOT NULL DEFAULT '2020-07-01 10:00:00', wall datetime"
        let rows = [
            "(1, '2026-01-15 10:00:00.250', '2026-07-15 10:00:00', '2026-07-15 10:00:00')",
            "(2, '2026-10-25 00:30:00', '2026-10-25 01:30:00', '2026-10-25 02:30:00')",
            "(3, '0000-00-00 00:00:00', '0000-00-00 00:00:00', NULL)", "(4, NULL, '1970-01-01 00:00:01', NULL)",
        ]
        return [
            "SET SESSION sql_mode = '', time_zone = '+00:00'", "CREATE TABLE moments (\(columns))",
            "INSERT INTO moments VALUES " + rows.joined(separator: ", "),
        ]
    }()

    /// Without its tables of time zones a server knows offsets only.
    private static func useOtherZones(_ source: Session, _ target: Session) async throws {
        let isUnknown = try await BackupRoundTrip.rows("SELECT CONVERT_TZ('2026-07-01', 'UTC', 'Europe/Berlin') IS NULL", on: source)
        let zone = isUnknown == [[.int(0)]] ? "Europe/Berlin" : "+07:00"
        _ = try await BackupRoundTrip.rows("SET SESSION time_zone = '\(zone)'", on: source)
        _ = try await BackupRoundTrip.rows("SET SESSION time_zone = '-05:00'", on: target)
    }

    /// The person who backs up and the one who restores work in other time
    /// zones, and in autumn an hour comes twice.
    @Test(arguments: TestServer.mysqlFamily, [true, false])
    func mysqlTimestampsKeepTheirMoment(server: TestServer, onOwnConnection: Bool) async throws {
        try await BackupRoundTrip.run(
            .mysql, server, setup: Self.moments,
            copy: { source, target in
                try await Self.useOtherZones(source, target)
                guard onOwnConnection else { return try await BackupRoundTrip.backUpAndRestore(nil, from: source, into: target) }
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-zone-\(UUID().uuidString).sql")
                defer { try? FileManager.default.removeItem(at: file) }
                try await BackupService.backUp(source, to: file)
                let report = try await SQLScriptRunner.run(file, on: target, options: .restore(on: target))
                #expect(report.isComplete, "\(report)")
                return try String(contentsOf: file, encoding: .utf8)
            }
        ) { trip in
            // A row with the default of the column.
            try await trip.source("INSERT INTO moments (id) VALUES (5)")
            try await trip.target("INSERT INTO moments (id) VALUES (5)")
            try await trip.expectSameRows([
                "SELECT id, UNIX_TIMESTAMP(at), UNIX_TIMESTAMP(since), CAST(wall AS CHAR) FROM moments ORDER BY id",
            ])
            #expect(trip.text.contains("2026-10-25 00:30:00") && trip.text.contains("2026-10-25 01:30:00"))
            // Each session is still in its own.
            #expect(try await trip.target("SELECT @@SESSION.time_zone") == [[.text("-05:00")]])
            #expect(try await trip.restoreUntilFailure() == 1)
            #expect(try await trip.target("SELECT @@SESSION.time_zone") == [[.text("-05:00")]])
            #expect(try await trip.source("SELECT @@SESSION.time_zone") != [[.text("+00:00")]])
        }
    }

    /// A backup on the connection of the editor takes long, and the user can
    /// change the time zone there between two tables.
    @Test(arguments: TestServer.mysqlFamily)
    func aTimeZoneThatChangesMeanwhileMovesNothing(server: TestServer) async throws {
        try await BackupRoundTrip.run(.mysql, server, setup: Self.moments, copy: { _, _ in "" }) { trip in
            try await trip.source("SET SESSION time_zone = '+00:00'")
            let catalog = SchemaCatalog(session: trip.sourceSession)
            let table = SchemaObject(kind: .table, name: "moments")
            let dump = try await catalog.schemaDump(of: [table], wholeDatabase: false, forBackup: true, in: nil)
            let query = try #require(dump?.rows.first?.query)
            let before = try await trip.source(query)
            try await trip.source("SET SESSION time_zone = '+07:00'")
            let after = try await trip.source(query)
            #expect(before.count == 4 && before.first?.contains(.text("2026-07-15 10:00:00")) == true, "\(before)")
            #expect(withoutLastZeros(before) == withoutLastZeros(after))
        }
    }

    /// The two ways to read a value write the parts of a second with another
    /// number of zeros.
    private func withoutLastZeros(_ rows: [[BerryValue]]) -> [[String]] {
        rows.map { row in
            row.map { value in
                var text = "\(value)"
                if case .text(let found) = value { text = found }
                guard text.contains(".") else { return text }
                while text.hasSuffix("0") { text.removeLast() }
                return text.hasSuffix(".") ? String(text.dropLast()) : text
            }
        }
    }

    /// The rows of a table tab that are read again for an SQL file, with the
    /// definition of the table.
    @Test(arguments: TestServer.mysqlFamily)
    func anSQLExportKeepsTheMoments(server: TestServer) async throws {
        try await BackupRoundTrip.run(.mysql, server, setup: Self.moments, copy: { source, target in
            try await Self.useOtherZones(source, target)
            let table = TableRef(name: "moments")
            let rules = try await SchemaCatalog(session: source).insertRules(for: table)
            let whole = try #require(rules.wholeTable)
            let createTable = try #require(whole.createTable)
            let format = ExportFormat.sqlInsert(
                table: table, dialect: source.dialect, ddlHeader: createTable + ";",
                rules: TableInsertRules(opening: whole.opening, closing: whole.closing)
            )
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-export-\(UUID().uuidString).sql")
            defer { try? FileManager.default.removeItem(at: file) }
            try Data().write(to: file)
            let handle = try FileHandle(forWritingTo: file)
            let rows = QueryService.execute("SELECT \(whole.columns) FROM moments", on: source, autoLimit: nil, recordHistory: false)
            _ = try await ExportEngine.export(stream: rows, to: handle, format: format)
            try handle.close()
            // An export sets no mode, and the default one refuses a zero date.
            _ = try await BackupRoundTrip.rows("SET SESSION sql_mode = ''", on: target)
            let report = try await SQLScriptRunner.run(file, on: target, options: .restore(on: target))
            #expect(report.isComplete, "\(report)")
            return try String(contentsOf: file, encoding: .utf8)
        }) { trip in
            try await trip.source("INSERT INTO moments (id) VALUES (5)")
            try await trip.target("INSERT INTO moments (id) VALUES (5)")
            try await trip.expectSameRows([
                "SELECT id, UNIX_TIMESTAMP(at), UNIX_TIMESTAMP(since), CAST(wall AS CHAR) FROM moments ORDER BY id",
            ])
            #expect(try await trip.target("SELECT @@SESSION.time_zone") == [[.text("-05:00")]])
        }
    }

    /// The rows of a grid, read before `SET time_zone` and exported after it.
    @Test(arguments: TestServer.mysqlFamily)
    func anSQLExportOfLoadedRowsNamesTheirZone(server: TestServer) async throws {
        let createTable = "CREATE TABLE visits (id int NOT NULL PRIMARY KEY, at timestamp(3) NULL)"
        let setup = [
            "SET SESSION time_zone = '+00:00'", createTable,
            "INSERT INTO visits VALUES (1, '2026-01-15 10:00:00.250'), (2, '2026-07-15 10:00:00'), (3, NULL)",
        ]
        try await BackupRoundTrip.run(.mysql, server, setup: setup, copy: { source, target in
            try await Self.useOtherZones(source, target)
            var columns: [ColumnMeta] = [], rows: [[BerryValue]] = [], zones: Set<String> = [""]
            for try await event in QueryService.execute("SELECT * FROM visits ORDER BY id", on: source, autoLimit: nil, recordHistory: false) {
                switch event {
                case .columns(let metas): columns = metas
                case .rows(let batch): rows += batch
                case .complete(let stats): zones = stats.timestampZones
                }
            }
            let zone = try #require(zones.first)
            #expect(zones.count == 1 && !zone.isEmpty, "\(zones)")
            _ = try await BackupRoundTrip.rows("SET SESSION time_zone = '+00:00'", on: source)

            let table = TableRef(name: "visits")
            let rules = try await SchemaCatalog(session: source).insertRules(for: table, rowsIn: zones)
            #expect(rules.opening.last == "SET SESSION time_zone = '\(zone)';", "\(rules.opening)")
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-export-\(UUID().uuidString).sql")
            defer { try? FileManager.default.removeItem(at: file) }
            let format = ExportFormat.sqlInsert(table: table, dialect: source.dialect, ddlHeader: createTable + ";", rules: rules)
            _ = try await ExportEngine.export(columns: columns, rows: rows, to: file, format: format)
            let report = try await SQLScriptRunner.run(file, on: target, options: .restore(on: target))
            #expect(report.isComplete, "\(report)")
            return try String(contentsOf: file, encoding: .utf8)
        }) { trip in
            try await trip.expectSameRows(["SELECT id, UNIX_TIMESTAMP(at) FROM visits ORDER BY id"])
            #expect(try await trip.target("SELECT @@SESSION.time_zone") == [[.text("-05:00")]])
        }
    }

    /// Read as version 1.2.2 wrote it, which marks no end of a body.
    @Test(arguments: TestServer.mysqlFamily)
    func aMySQLBackupOfAnEarlierVersionComesBack(server: TestServer) async throws {
        try await BackupRoundTrip.run(.mysql, server, setup: Array(MySQLBackupFixture.routines.dropLast(2)), copy: { source, target in
            var modules: [(kind: String, name: String, text: String)] = []
            for (kind, name) in [("FUNCTION", "plain_one"), ("PROCEDURE", "clear_log"), ("TRIGGER", "log_ai")] {
                let text = try await BackupRoundTrip.rows("SHOW CREATE \(kind) \(name)", on: source)[0][2].displayString
                modules.append((kind, name, try #require(text)))
            }
            return try await BackupRoundTrip.copyAsVersion1(tables: ["items", "log"], modules: modules, from: source, into: target)
        }) { trip in
            try await trip.expectSameRows(["SELECT * FROM items ORDER BY id", "SELECT m FROM log ORDER BY m"])
            try await trip.expectSameCatalog(MySQLBackupFixture.routineCatalog)
        }
    }

    /// Bodies hold statements that delete the rows just restored, each valid
    /// on its own, so a reader that ends a statement at the `;` before one
    /// runs it.
    @Test(arguments: TestServer.mysqlFamily)
    func mysqlTriggerAndProcedureSurvive(server: TestServer) async throws {
        try await BackupRoundTrip.run(.mysql, server, setup: MySQLBackupFixture.routines) { trip in
            try await trip.expectSameRows(["SELECT * FROM items ORDER BY id", "SELECT m FROM log ORDER BY m"])
            try await trip.expectSameCatalog(MySQLBackupFixture.routineCatalog)
            // What came back works.
            try await trip.target("CALL clear_log(1)")
            #expect(try await trip.target("SELECT m FROM log") == [])
            try await trip.target("INSERT INTO log VALUES ('fires')")
            #expect(try await trip.target("SELECT COUNT(*) FROM items") == [[.int(0)]])
        }
    }
}

/// The same on SQL Server. A suite of its own, because
/// `scripts/test-docker.sh` runs the suites named after SQL Server without
/// parallelism.
@Suite("SQL Server backup round trip", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerBackupRoundTripTests {
    @Test(arguments: TestServer.sqlServerFamily)
    func tablesComeBackWhole(server: TestServer) async throws {
        try await BackupRoundTrip.run(.sqlserver, server, setup: SQLServerBackupFixture.tables) { trip in
            try await trip.expectSameCatalog(SQLServerBackupFixture.catalog)
            #expect(try await trip.target(
                "SELECT max_length, is_nullable FROM sys.columns WHERE object_id = OBJECT_ID('customers') AND name = 'email'"
            ) == [[.int(200), .bool(false)]])
            try await trip.expectSameRows([
                "SELECT id, email, note, score, CONVERT(varchar(40), joined, 126) FROM customers ORDER BY id",
                """
                SELECT id, customer_id, code, qty, doubled, CONVERT(varchar(40), at, 126), CONVERT(varchar(40), at_offset, 126),
                       CONVERT(varchar(20), day, 126), CONVERT(varchar(20), clock, 126), CONVERT(varchar(40), price, 2),
                       CONVERT(varchar(36), token), CONVERT(varchar(100), raw, 1), path.ToString(), place.STAsText(),
                       CONVERT(nvarchar(100), doc), CONVERT(varchar(40), moment, 126)
                FROM a_orders ORDER BY id
                """,
                "SELECT COUNT(*) FROM never_filled",
            ])
            try await trip.target("INSERT INTO customers (email) VALUES ('new@example.com')")
            #expect(try await trip.target("SELECT id FROM customers WHERE email = 'new@example.com'") == [[.int(4)]])
            try await trip.target("INSERT INTO a_orders (customer_id, code) VALUES (1, 'new')")
            #expect(try await trip.target("SELECT MAX(id) FROM a_orders") == [[.int(130)]])
            try await trip.target("INSERT INTO emptied (v) VALUES (1)")
            #expect(try await trip.target("SELECT id FROM emptied") == [[.int(3)]])
        }
    }

    @Test(arguments: TestServer.sqlServerFamily)
    func typesSequencesAndViewsComeBack(server: TestServer) async throws {
        try await BackupRoundTrip.run(.sqlserver, server, setup: SQLServerBackupFixture.everythingElse) { trip in
            try await trip.expectSameCatalog(SQLServerBackupFixture.catalog)
            try await trip.expectSameRows([
                "SELECT id, number, phone, label FROM sales.tickets ORDER BY id",
                "SELECT * FROM sales.a_totals ORDER BY 1",
                "SELECT NEXT VALUE FOR sales.ticket_number",
            ])
            // Every object that is left out is named.
            #expect(trip.text.contains("ticket_xml"))
            // The definition the app shows is not cut at the 4,096 bytes the
            // server sends of one value.
            let long = SchemaObject(kind: .procedure, name: "long_text", database: "sales")
            let shown = try await SchemaCatalog(session: trip.sourceSession).ddl(of: long)
            #expect(shown.contains(SQLServerBackupFixture.longProcedure))
        }
    }

    /// A procedure made with two settings off is made again with them off.
    @Test(arguments: TestServer.sqlServerFamily)
    func aRestoreThatStopsLeavesTheSettingsOn(server: TestServer) async throws {
        let setup = ["SET QUOTED_IDENTIFIER OFF", "SET ANSI_NULLS OFF", "CREATE PROCEDURE quoted AS SELECT \"it's\" AS a"]
        try await BackupRoundTrip.run(.sqlserver, server, setup: setup) { trip in
            let failures = try await trip.restoreUntilFailure()
            #expect(failures == 1)
            // 32 is ANSI_NULLS and 256 QUOTED_IDENTIFIER
            // (https://learn.microsoft.com/en-us/sql/database-engine/configure-windows/configure-the-user-options-server-configuration-option).
            let settings = try await trip.target("SELECT @@OPTIONS & 288")
            #expect(settings == [[.int(288)]])
        }
    }

    /// Read as version 1.2.2 wrote it, which marks no end of a body.
    @Test(arguments: TestServer.sqlServerFamily)
    func aBackupOfAnEarlierVersionComesBack(server: TestServer) async throws {
        let setup = SQLServerBackupFixture.routines.filter { !$0.hasPrefix("SET QUOTED") && !$0.hasPrefix("CREATE PROCEDURE quoted") }
        try await BackupRoundTrip.run(.sqlserver, server, setup: setup, copy: { source, target in
            var modules: [(kind: String, name: String, text: String)] = []
            for (kind, name) in [
                ("VIEW", "names"), ("FUNCTION", "doubled"), ("PROCEDURE", "clear_log"), ("PROCEDURE", "both"), ("TRIGGER", "log_ai"),
            ] {
                let text = try await BackupRoundTrip.rows("SELECT OBJECT_DEFINITION(OBJECT_ID('\(name)'))", on: source)[0][0].displayString
                modules.append((kind, name, try #require(text)))
            }
            return try await BackupRoundTrip.copyAsVersion1(tables: ["items", "log", "kept"], modules: modules, from: source, into: target)
        }) { trip in
            try await trip.expectSameRows(["SELECT * FROM items ORDER BY id", "SELECT m FROM log ORDER BY m", "SELECT * FROM kept"])
            for name in ["names", "doubled", "clear_log", "both", "log_ai"] {
                let query = "SELECT OBJECT_DEFINITION(OBJECT_ID('\(name)'))"
                let was = try await trip.source(query)[0][0].displayString, now = try await trip.target(query)[0][0].displayString
                // That version put a `;` after a definition that had none.
                #expect(now == was || now == was.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) + ";" })
            }
        }
    }

    /// Statements that share a batch are sent together, and the server goes
    /// on after one that failed.
    @Test(arguments: TestServer.sqlServerFamily)
    func aFailureWithinABatchIsReportedAndUndone(server: TestServer) async throws {
        try await BackupRoundTrip.run(.sqlserver, server, setup: SQLServerBackupFixture.routines) { trip in
            let script = """
                INSERT INTO items VALUES (20, NULL);
                GO
                DECLARE @id int = 10;
                INSERT INTO items VALUES (@id, NULL); INSERT INTO items VALUES (@id, NULL); INSERT INTO items VALUES (11, NULL);
                GO
                INSERT INTO items VALUES (30, NULL);
                """
            let report = try await trip.runOnTarget(script)
            #expect(report.stoppedBy?.line == 3)
            #expect(report.succeeded == 1 && report.kept == 0)
            #expect(try await trip.target("SELECT COUNT(*) FROM items WHERE id >= 10") == [[.int(0)]])
        }
    }

    /// As `mysqlTriggerAndProcedureSurvive`, with bodies that hold what
    /// could be taken for the end of a batch or of a string.
    @Test(arguments: TestServer.sqlServerFamily)
    func triggerAndProcedureSurvive(server: TestServer) async throws {
        try await BackupRoundTrip.run(.sqlserver, server, setup: SQLServerBackupFixture.routines) { trip in
            try await trip.expectSameRows(["SELECT * FROM items ORDER BY id", "SELECT m FROM log ORDER BY m", "SELECT * FROM kept"])
            try await trip.expectSameCatalog(SQLServerBackupFixture.catalog.filter { ["objects", "modules", "triggers"].contains($0.part) })
            // What came back works.
            try await trip.target("EXEC clear_log 1")
            #expect(try await trip.target("SELECT m FROM log") == [])
            try await trip.target("INSERT INTO log VALUES ('fires')")
            #expect(try await trip.target("SELECT COUNT(*) FROM items") == [[.int(0)]])
        }
    }

    /// A graph table has columns that no query may read. It is named, and
    /// the rest of the database is backed up.
    @Test(arguments: TestServer.sqlServerFamily)
    func graphTableIsNamed(server: TestServer) async throws {
        try await BackupRoundTrip.run(.sqlserver, server, setup: [
            "CREATE TABLE people (id int NOT NULL PRIMARY KEY, name nvarchar(20) NULL) AS NODE", "CREATE TABLE knows AS EDGE",
            "INSERT INTO people (id, name) VALUES (1, N'An')",
            "CREATE TABLE plain (id int NOT NULL)", "INSERT INTO plain VALUES (7)",
        ]) { trip in
            for name in ["people", "knows"] { #expect(trip.text.contains("-- Not in this backup: graph table dbo.\(name) (")) }
            try await trip.expectSameRows(["SELECT id FROM plain"])
        }
    }

    /// The definition the app shows makes the same table.
    @Test(arguments: TestServer.sqlServerFamily)
    func definitionMakesTheSameTable(server: TestServer) async throws {
        let tables = ["customers", "a_orders", "no_rows", "odd.na]me", "never_filled", "emptied"]
            .map { SchemaObject(kind: .table, name: $0, database: "dbo") }
        try await BackupRoundTrip.run(
            .sqlserver, server, setup: BackupRoundTrip.structure(SQLServerBackupFixture.tables),
            copy: {
                try await BackupRoundTrip.runDefinitions(of: tables, from: $0, on: $1)
            }
        ) { trip in
            try await trip.expectSameCatalog(SQLServerBackupFixture.catalog)
        }
    }

    /// A table brings the types, sequences and functions it needs, and
    /// nothing else.
    @Test(arguments: TestServer.sqlServerFamily)
    func chosenTableBringsWhatItNeeds(server: TestServer) async throws {
        let chosen = [SchemaObject(kind: .table, name: "tickets", database: "sales")]
        try await BackupRoundTrip.run(
            .sqlserver, server, setup: SQLServerBackupFixture.everythingElse,
            copy: { try await BackupRoundTrip.backUpAndRestore(chosen, from: $0, into: $1) }
        ) { trip in
            try await trip.expectSameRows(["SELECT id, number, phone, label FROM sales.tickets ORDER BY id"])
            #expect(!trip.text.contains("a_totals") && !trip.text.contains("id_list"))
            #expect(!trip.text.contains("Not in this backup"))
        }
    }
}

/// libSQL has one database per server here, so its backup goes into a SQLite
/// file, which takes the same statements.
@Suite("Backup from libSQL", .enabled(if: LibSQLTestServer.libsql != nil), .oneAtATimeOnLibSQL)
struct LibSQLBackupServerTests {
    @Test func tableComesBackWhole() async throws {
        DriverRegistry.register(LibSQLDriver.self)
        DriverRegistry.register(SQLiteDriver.self)
        let server = try #require(LibSQLTestServer.libsql)
        let path = NSTemporaryDirectory() + "berry-libsql-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let manager = ConnectionManager()
        let source = try await manager.open(.libsql(
            host: "http://\(server.host):\(server.port)", port: server.port, authToken: server.authToken, tlsMode: .disable
        ))
        let target = try await manager.open(.sqlite(path: path))
        let table = "backup_\(UUID().uuidString.prefix(8).lowercased())"
        for sql in [
            """
            CREATE TABLE \(table) (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, raw BLOB, ratio REAL,
                                   doubled INTEGER GENERATED ALWAYS AS (id * 2) STORED)
            """,
            "CREATE UNIQUE INDEX \(table)_name ON \(table) (name)",
            "INSERT INTO \(table) (name, raw, ratio) VALUES ('An', X'00FF', 0.1), ('Binh', NULL, NULL), ('Chi', NULL, 2)",
            "DELETE FROM \(table) WHERE id = 3",
        ] { _ = try await BackupRoundTrip.rows(sql, on: source) }
        let same = [
            "SELECT sql FROM sqlite_master WHERE tbl_name = '\(table)' AND sql IS NOT NULL ORDER BY name",
            "SELECT * FROM \(table) ORDER BY id", "SELECT seq FROM sqlite_sequence WHERE name = '\(table)'",
        ]
        var rows: [(source: [[BerryValue]], target: [[BerryValue]])] = []
        var text = "", failure: (any Error)?
        do {
            text = try await BackupRoundTrip.backUpAndRestore([SchemaObject(kind: .table, name: table)], from: source, into: target)
            for sql in same {
                rows.append((try await BackupRoundTrip.rows(sql, on: source), try await BackupRoundTrip.rows(sql, on: target)))
            }
        } catch {
            failure = error
        }
        _ = try? await BackupRoundTrip.rows("DROP TABLE \(table)", on: source)
        await manager.close(source.id)
        await manager.close(target.id)

        if let failure { throw failure }
        #expect(text.components(separatedBy: "CREATE UNIQUE INDEX").count == 2)
        #expect(!text.contains("Not in this backup"))
        for (index, sql) in same.enumerated() {
            #expect(!rows[index].source.isEmpty, "\(sql)")
            #expect(rows[index].source == rows[index].target, "\(sql)")
        }
    }
}

// MARK: - The round trip

/// Connects as to a server whose default mode is ANSI.
private struct MySQLInANSIDriver: DatabaseDriver {
    static let id = MySQLDriver.id
    static let displayName = MySQLDriver.displayName
    static let capabilities = MySQLDriver.capabilities
    static let dialect = MySQLDriver.dialect

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        let connection = try await MySQLDriver().connect(config)
        for try await _ in connection.execute("SET SESSION sql_mode = 'ANSI,STRICT_ALL_TABLES'") {}
        return connection
    }
}

/// Two databases of one server: the one backed up and the one restored into.
struct BackupRoundTrip: Sendable {
    static let servers = TestServer.postgresFamily + TestServer.mysqlFamily

    let sourceSession: Session
    private let targetSession: Session
    private let databases: (source: String, target: String)
    /// The backup file, or the definitions.
    let text: String

    @discardableResult
    func source(_ sql: String) async throws -> [[BerryValue]] { try await Self.rows(sql, on: sourceSession) }

    @discardableResult
    func target(_ sql: String) async throws -> [[BerryValue]] { try await Self.rows(sql, on: targetSession) }

    /// Each query lists one part of the catalog, a row for each item. `%DB%`
    /// stands for the database it is asked in, and the name of the source in
    /// an answer reads as the target's.
    func expectSameCatalog(_ queries: [(part: String, sql: String)]) async throws {
        for (part, sql) in queries {
            let was = try await source(sql.replacingOccurrences(of: "%DB%", with: databases.source)).map(described)
            let now = try await target(sql.replacingOccurrences(of: "%DB%", with: databases.target)).map(described)
            let lost = Set(was).subtracting(now).sorted(), added = Set(now).subtracting(was).sorted()
            #expect(lost.isEmpty, "\(part): lost \(lost), instead \(added)")
            #expect(added.isEmpty, "\(part): added \(added)")
            #expect(was.count == now.count, "\(part)")
        }
    }

    func expectSameRows(_ queries: [String]) async throws {
        for sql in queries {
            let was = try await source(sql)
            let now = try await target(sql)
            #expect(!was.isEmpty, "\(sql)")
            #expect(was == now, "\(sql)")
        }
    }

    /// Restores the file once more, up to the first statement that fails
    /// because its object is there. Returns the number of failures.
    func restoreUntilFailure() async throws -> Int {
        let dump = FileManager.default.temporaryDirectory.appendingPathComponent("berry-backup-\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: dump) }
        try text.write(to: dump, atomically: true, encoding: .utf8)
        return try await SQLScriptRunner.run(dump, on: targetSession, options: .restore(on: targetSession)).failures.count
    }

    func runOnTarget(_ script: String) async throws -> SQLScriptRunner.Report {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-script-\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: file) }
        try script.write(to: file, atomically: true, encoding: .utf8)
        return try await SQLScriptRunner.run(file, on: targetSession, options: .restore(on: targetSession))
    }

    /// Writes a file in the layout of version 1.2.2 and restores it.
    static func copyAsVersion1(
        tables: [String], modules: [(kind: String, name: String, text: String)], from source: Session, into target: Session
    ) async throws -> String {
        let dump = FileManager.default.temporaryDirectory.appendingPathComponent("berry-backup-\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: dump) }
        try "-- BerryDB backup — \(source.displayName)\n".write(to: dump, atomically: true, encoding: .utf8)
        let handle = try FileHandle(forWritingTo: dump)
        defer { try? handle.close() }
        try handle.seekToEnd()
        func write(_ text: String) throws { try handle.write(contentsOf: Data(text.utf8)) }
        func terminated(_ definition: String) -> String {
            let trimmed = definition.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.hasSuffix(";") ? trimmed + "\n" : trimmed + ";\n"
        }
        let schema = source.config.driver == .sqlserver ? "dbo" : nil
        for table in tables {
            let object = SchemaObject(kind: .table, name: table, database: schema)
            try write("\n-- TABLE: \(table)\n" + terminated(try await SchemaCatalog(session: source).ddl(of: object)) + "\n-- Data: \(table)\n")
            try await ExportEngine.export(
                stream: QueryService.execute("SELECT * FROM \(table)", on: source, autoLimit: nil, recordHistory: false), to: handle,
                format: .sqlInsert(table: TableRef(database: schema, name: table), dialect: source.dialect, batchSize: 100)
            )
            try write("\n")
        }
        for module in modules { try write("\n-- \(module.kind): \(module.name)\n" + terminated(module.text)) }
        let report = try await SQLScriptRunner.run(dump, on: target, options: .restore(on: target))
        #expect(report.isComplete, "\(report)")
        return try String(contentsOf: dump, encoding: .utf8)
    }

    private func described(_ row: [BerryValue]) -> String {
        row.map { $0.displayString ?? "NULL" }.joined(separator: " | ")
            .replacingOccurrences(of: databases.source, with: databases.target)
    }

    /// Only what makes objects, so that no counter has moved.
    static func structure(_ setup: [String]) -> [String] {
        setup.filter { !$0.hasPrefix("INSERT") && !$0.hasPrefix("DELETE") }
    }

    /// Runs the definition of each object, as the app shows it, on `target`.
    static func runDefinitions(of objects: [SchemaObject], from source: Session, on target: Session) async throws -> String {
        var text = ""
        for object in objects {
            let definition = try await SchemaCatalog(session: source).ddl(of: object)
            text += definition + "\n"
            for statement in try StatementSplitter.split(definition, driver: target.config.driver) { _ = try await rows(statement.sql, on: target) }
        }
        return text
    }

    /// Returns the text of the backup.
    static func backUpAndRestore(_ objects: [SchemaObject]?, from source: Session, into target: Session) async throws -> String {
        let dump = FileManager.default.temporaryDirectory.appendingPathComponent("berry-backup-\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: dump) }
        try await BackupService.backupSQL(session: source, objects: objects, to: dump)
        let result = try await SQLScriptRunner.run(dump, on: target, options: .restore(on: target))
        for failed in result.failures { Issue.record("Not restored, line \(failed.line): \(failed.error.localizedDescription)") }
        #expect(result.isComplete, "\(result)")
        #expect(result.kept == result.succeeded)
        return try String(contentsOf: dump, encoding: .utf8)
    }

    /// `copy` brings the source, its first session, to the empty target and
    /// returns the text it used.
    static func run(
        _ driver: DriverID, _ server: TestServer, setup: [String],
        copy: (Session, Session) async throws -> String = { try await backUpAndRestore(nil, from: $0, into: $1) },
        _ body: (BackupRoundTrip) async throws -> Void
    ) async throws {
        DriverRegistry.register(PostgresDriver.self)
        DriverRegistry.register(MySQLDriver.self)
        DriverRegistry.register(SQLServerDriver.self)
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let databases = (source: "berry_from_\(suffix)", target: "berry_into_\(suffix)")
        let manager = ConnectionManager()
        func open(_ database: String?) async throws -> Session {
            try await manager.open(ConnectionConfig(
                driver: driver, name: server.label, host: server.host, port: server.port,
                username: server.username, password: server.password, database: database
            ))
        }
        let admin = try await open(server.database)
        var sessions: [Session] = []
        var failure: (any Error)?
        do {
            for name in [databases.source, databases.target] {
                _ = try await rows("CREATE DATABASE \(name)", on: admin)
                sessions.append(try await open(name))
            }
            for sql in setup { _ = try await rows(sql, on: sessions[0]) }
            // The backup is made on a session as the app opens one, not with
            // the settings that `setup` made its objects under.
            await manager.close(sessions[0].id)
            sessions[0] = try await open(databases.source)
            let text = try await copy(sessions[0], sessions[1])
            try await body(BackupRoundTrip(
                sourceSession: sessions[0], targetSession: sessions[1], databases: databases, text: text
            ))
        } catch {
            failure = error
        }
        for session in sessions { await manager.close(session.id) }
        for name in [databases.source, databases.target] {
            if driver == .sqlserver {
                _ = try? await rows("ALTER DATABASE \(name) SET SINGLE_USER WITH ROLLBACK IMMEDIATE", on: admin)
            }
            _ = try? await rows("DROP DATABASE \(name)", on: admin)
        }
        await manager.close(admin.id)
        if let failure { throw failure }
    }

    static func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }
}

// MARK: - PostgreSQL

private enum PostgresBackupFixture {
    static let tables = [
        """
        CREATE TABLE customers (
            id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
            email varchar(200) NOT NULL,
            note text,
            score numeric(10,2) DEFAULT 1.5,
            joined timestamptz(3) DEFAULT now(),
            CONSTRAINT customers_email_key UNIQUE (email),
            CONSTRAINT score_positive CHECK (score >= 0)
        )
        """,
        """
        CREATE TABLE a_orders (
            id bigserial PRIMARY KEY,
            customer_id integer NOT NULL CONSTRAINT order_customer REFERENCES customers (id) ON UPDATE CASCADE ON DELETE CASCADE,
            code char(3) DEFAULT 'x;y',
            qty integer NOT NULL DEFAULT 2,
            doubled integer GENERATED ALWAYS AS (qty * 2) STORED,
            tags text[], waits interval, payload jsonb, day date, raw bytea, ratio double precision,
            slot int4range,
            CONSTRAINT no_overlap EXCLUDE USING gist (slot WITH &&)
        )
        """,
        "CREATE INDEX orders_code ON a_orders (lower(code) DESC, qty) INCLUDE (day) WHERE qty > 0",
        "CREATE UNIQUE INDEX orders_unique ON a_orders (customer_id, code) NULLS NOT DISTINCT",
        "CREATE TABLE \"Mixed Case\" (\"Key\" smallint PRIMARY KEY DEFERRABLE INITIALLY DEFERRED, \"odd \"\"name\" varchar)",
        "CREATE UNLOGGED TABLE no_rows (a int, b int, UNIQUE (a, b), FOREIGN KEY (a) REFERENCES customers (id) NOT VALID)",
        "CREATE STATISTICS orders_stats (dependencies) ON customer_id, qty FROM a_orders",
        "COMMENT ON TABLE customers IS 'People; who''s who'",
        "COMMENT ON COLUMN customers.note IS 'Free text'",
        "COMMENT ON CONSTRAINT score_positive ON customers IS 'Never below zero'",
        "COMMENT ON INDEX orders_code IS 'For the search'",
        """
        INSERT INTO customers (email, note, joined) VALUES
            ('a@example.com', 'It''s; fine', '2024-03-04 05:06:07.123+00'), ('b@example.com', NULL, NULL), ('c@example.com', NULL, NULL)
        """,
        """
        INSERT INTO a_orders (customer_id, code, qty, tags, waits, payload, day, raw, ratio, slot) VALUES
            (1, 'a', 3, '{x,"y, z",NULL}', '1 day 02:03:04', '{"k": [1, "v"]}', '2024-02-29', '\\x00ff', 0.1, '[1,5)'),
            (1, 'b', 1, NULL, NULL, NULL, NULL, NULL, 'NaN', '[5,9)'), (2, 'c', 0, NULL, NULL, NULL, NULL, NULL, NULL, NULL),
            (2, 'd', 0, NULL, NULL, NULL, NULL, NULL, NULL, NULL)
        """,
        "DELETE FROM customers WHERE id = 3",
        "DELETE FROM a_orders WHERE id = 4",
        "INSERT INTO \"Mixed Case\" VALUES (1, 'one')",
    ]

    static let everythingElse = [
        "CREATE SCHEMA app",
        "COMMENT ON SCHEMA app IS 'The application'",
        "CREATE EXTENSION citext WITH SCHEMA public",
        "CREATE TYPE app.state AS ENUM ('open', 'in progress', 'done')",
        "CREATE DOMAIN app.score AS numeric(5,1) DEFAULT 0 NOT NULL CONSTRAINT in_range CHECK (VALUE BETWEEN 0 AND 100)",
        "CREATE TYPE app.point AS (x integer, label varchar(20))",
        "CREATE TYPE app.score_range AS RANGE (subtype = numeric)",
        "CREATE SEQUENCE app.ticket_number AS integer START WITH 100 INCREMENT BY 10 MAXVALUE 100000 CACHE 1 CYCLE",
        "CREATE FUNCTION app.new_label() RETURNS text LANGUAGE sql AS $$ SELECT 'label; ' || 1 $$",
        "CREATE FUNCTION app.is_known(name text) RETURNS boolean LANGUAGE plpgsql IMMUTABLE AS $f$ BEGIN RETURN name <> ''; END $f$",
        """
        CREATE TABLE app.tickets (
            id integer GENERATED BY DEFAULT AS IDENTITY (START WITH 5 INCREMENT BY 5) PRIMARY KEY,
            state app.state NOT NULL DEFAULT 'open',
            owner public.citext CHECK (app.is_known(owner::text)),
            points app.score,
            pos app.point,
            during app.score_range,
            number integer DEFAULT nextval('app.ticket_number'),
            label text COLLATE "C" DEFAULT app.new_label()
        )
        """,
        "INSERT INTO app.tickets (state, owner, pos, during) VALUES ('in progress', 'An', ROW(1, 'a, b'), '[1,2)'), ('done', 'BINH', NULL, NULL)",
        "CREATE VIEW app.z_open AS SELECT id, number FROM app.tickets WHERE state <> 'done'::app.state",
        "CREATE VIEW app.b_of_view WITH (security_barrier = true) AS SELECT id FROM app.z_open WHERE app.is_known('x')",
        "CREATE MATERIALIZED VIEW app.a_totals AS SELECT state::text AS state, count(*) AS n FROM app.tickets GROUP BY 1",
        "CREATE UNIQUE INDEX a_totals_state ON app.a_totals (state)",
        "CREATE MATERIALIZED VIEW app.not_filled AS SELECT 1 AS one WITH NO DATA",
        "CREATE FUNCTION app.first_ticket() RETURNS SETOF app.tickets LANGUAGE sql AS $$ SELECT * FROM app.tickets LIMIT 1 $$",
        "CREATE FUNCTION app.touch() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.label := 'touched'; RETURN NEW; END $$",
        "CREATE TRIGGER touch_ticket BEFORE INSERT ON app.tickets FOR EACH ROW EXECUTE FUNCTION app.touch()",
        "ALTER TABLE app.tickets DISABLE TRIGGER touch_ticket",
        "COMMENT ON VIEW app.z_open IS 'Not done'",
        "COMMENT ON TYPE app.state IS 'Of a ticket'",
        "COMMENT ON FUNCTION app.is_known(text) IS 'Not empty'",
        "CREATE TABLE app.events (at date NOT NULL, v integer DEFAULT 1, PRIMARY KEY (at)) PARTITION BY RANGE (at)",
        "CREATE TABLE app.a_events_2024 PARTITION OF app.events FOR VALUES FROM ('2024-01-01') TO ('2025-01-01')",
        "CREATE TABLE app.events_other PARTITION OF app.events DEFAULT",
        "CREATE INDEX events_v ON app.events (v)",
        "INSERT INTO app.events VALUES ('2024-05-06', 1), ('2026-01-02', 2)",
        "CREATE TABLE app.parent (a integer CHECK (a > 0))",
        "CREATE TABLE app.child (b integer) INHERITS (app.parent)",
        "ALTER TABLE app.tickets ENABLE ROW LEVEL SECURITY",
        "CREATE POLICY only_open ON app.tickets AS RESTRICTIVE FOR SELECT TO PUBLIC USING (state <> 'done'::app.state)",
        "CREATE RULE keep_events AS ON DELETE TO app.parent DO INSTEAD NOTHING",
        "CREATE RULE add_open AS ON INSERT TO app.z_open DO INSTEAD NOTHING",
        "CREATE STATISTICS app.totals_stats (ndistinct) ON state, n FROM app.a_totals",
        "CREATE FOREIGN DATA WRAPPER remote",
        "CREATE SERVER remote_files FOREIGN DATA WRAPPER remote",
        "CREATE USER MAPPING FOR CURRENT_USER SERVER remote_files OPTIONS (user 'reader', password 'hunter2')",
    ]

    private static let ours = "n.nspname NOT LIKE 'pg\\_%' AND n.nspname <> 'information_schema'"
    private static func notOfExtension(_ catalog: String, _ alias: String) -> String {
        "NOT EXISTS (SELECT 1 FROM pg_depend x WHERE x.classid = '\(catalog)'::regclass AND x.objid = \(alias).oid AND x.deptype = 'e')"
    }

    static let catalog: [(part: String, sql: String)] = [
        ("schemas", "SELECT nspname FROM pg_namespace n WHERE \(ours)"),
        ("extensions", "SELECT e.extname, n.nspname FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace"),
        ("relations", """
            SELECT n.nspname, c.relname, c.relkind::text, c.relpersistence::text, c.reloptions::text, c.relispopulated,
                   c.relrowsecurity, c.relispartition, pg_get_expr(c.relpartbound, c.oid), pg_get_partkeydef(c.oid)
            FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE \(ours) AND \(notOfExtension("pg_class", "c"))
            """),
        ("columns", """
            SELECT c.oid::regclass::text, a.attnum - (SELECT count(*) FROM pg_attribute g WHERE g.attrelid = a.attrelid AND g.attnum BETWEEN 1 AND a.attnum AND g.attisdropped),
                   a.attname, format_type(a.atttypid, a.atttypmod), a.attnotnull, a.attidentity::text, a.attgenerated::text,
                   a.attcollation::regcollation::text, pg_get_expr(d.adbin, d.adrelid)
            FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
            LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
            WHERE \(ours) AND a.attnum > 0 AND NOT a.attisdropped
            """),
        ("constraints", """
            SELECT k.conrelid::regclass::text, k.contypid::regtype::text, k.conname, k.contype::text, pg_get_constraintdef(k.oid),
                   k.convalidated, k.coninhcount
            FROM pg_constraint k JOIN pg_namespace n ON n.oid = k.connamespace WHERE \(ours)
            """),
        ("indexes", """
            SELECT pg_get_indexdef(i.indexrelid), i.indisvalid, i.indisprimary, i.indisunique
            FROM pg_index i JOIN pg_class c ON c.oid = i.indrelid JOIN pg_namespace n ON n.oid = c.relnamespace WHERE \(ours)
            """),
        ("inheritance", "SELECT inhrelid::regclass::text, inhparent::regclass::text, inhseqno FROM pg_inherits"),
        ("sequences", """
            SELECT schemaname, sequencename, data_type::text, start_value, min_value, max_value, increment_by, cycle, cache_size, last_value,
                   pg_get_serial_sequence('customers', 'id')
            FROM pg_sequences WHERE to_regclass('customers') IS NOT NULL
            UNION ALL
            SELECT schemaname, sequencename, data_type::text, start_value, min_value, max_value, increment_by, cycle, cache_size, last_value, ''
            FROM pg_sequences WHERE to_regclass('customers') IS NULL
            """),
        ("sequence owners", """
            SELECT d.objid::regclass::text, d.refobjid::regclass::text, d.refobjsubid, d.deptype::text
            FROM pg_depend d JOIN pg_class c ON c.oid = d.objid AND c.relkind = 'S'
            WHERE d.classid = 'pg_class'::regclass AND d.refclassid = 'pg_class'::regclass AND d.refobjsubid > 0
            """),
        ("types", """
            SELECT n.nspname, t.typname, t.typtype::text, format_type(t.typbasetype, t.typtypmod), t.typnotnull, t.typdefault,
                   (SELECT string_agg(e.enumlabel, ',' ORDER BY e.enumsortorder) FROM pg_enum e WHERE e.enumtypid = t.oid)
            FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
            WHERE \(ours) AND \(notOfExtension("pg_type", "t"))
            """),
        ("routines", """
            SELECT pg_get_functiondef(p.oid) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE \(ours) AND p.prokind IN ('f', 'p') AND \(notOfExtension("pg_proc", "p"))
            """),
        ("views", """
            SELECT c.oid::regclass::text, pg_get_viewdef(c.oid) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE \(ours) AND c.relkind IN ('v', 'm')
            """),
        ("triggers", "SELECT pg_get_triggerdef(oid), tgenabled::text FROM pg_trigger WHERE NOT tgisinternal"),
        ("rules", "SELECT definition FROM pg_rules WHERE schemaname <> 'pg_catalog'"),
        ("policies", "SELECT schemaname, tablename, policyname, permissive, roles::text, cmd, qual, with_check FROM pg_policies"),
        ("statistics", "SELECT pg_get_statisticsobjdef(oid) FROM pg_statistic_ext"),
        ("comments", """
            SELECT o.type, o.identity, d.description
            FROM pg_description d, pg_identify_object(d.classoid, d.objoid, d.objsubid) o
            WHERE d.objoid >= 16384 AND o.type <> 'extension'
            """),
    ]
}

// MARK: - MySQL and MariaDB

private enum MySQLBackupFixture {
    static let tables = [
        """
        CREATE TABLE customers (
            id INT AUTO_INCREMENT PRIMARY KEY,
            email VARCHAR(200) NOT NULL UNIQUE,
            note TEXT NULL,
            score DECIMAL(10,2) DEFAULT 1.5,
            CONSTRAINT score_positive CHECK (score >= 0)
        ) ENGINE = InnoDB COMMENT = 'People; who''s who'
        """,
        """
        CREATE TABLE a_orders (
            id INT AUTO_INCREMENT PRIMARY KEY,
            customer_id INT NOT NULL,
            code VARCHAR(10) DEFAULT 'x;y',
            qty INT NOT NULL DEFAULT 2,
            doubled INT GENERATED ALWAYS AS (qty * 2) STORED,
            KEY orders_code (code, qty),
            CONSTRAINT order_customer FOREIGN KEY (customer_id) REFERENCES customers (id) ON DELETE CASCADE
        ) ENGINE = InnoDB
        """,
        """
        CREATE TABLE kinds (
            id INT PRIMARY KEY, at TIME(3), bits BIT(4), made YEAR, doc JSON, raw BLOB, moment DATETIME(6), state ENUM('a', 'b;'), hidden INT INVISIBLE,
            stamp TIMESTAMP(3) NULL, day DATE, nothing DATETIME, ratio DOUBLE, small FLOAT, shape GEOMETRY, flags SET('x', 'y'), bin BINARY(3)
        )
        """,
        """
        INSERT INTO kinds (id, at, bits, made, doc, raw, moment, state, hidden, stamp, day, ratio, small, shape, flags, bin) VALUES
            (0, '-25:01:02.345', b'1010', 2024, '{"k": [1, "v"]}', X'00FF', '2024-03-04 05:06:07.123456', 'b;', 9,
             '2024-03-04 05:06:07.123', '2024-02-29', 0.1, 0.1, ST_GeomFromText('POINT(1 2)'), 'x,y', X'0001')
        """,
        "INSERT IGNORE INTO kinds (id, day, nothing) VALUES (1, '0000-00-00', '0000-00-00')",
        "INSERT INTO customers (id, email, note) VALUES (1, 'a@example.com', 'It''s; fine'), (2, 'b@example.com', NULL)",
        "INSERT INTO a_orders (id, customer_id, code, qty) VALUES (1, 1, 'a', 3), (7, 2, 'b', 1)",
        "CREATE FUNCTION z_twice (n INT) RETURNS INT DETERMINISTIC RETURN n * 2",
        "CREATE VIEW z_orders AS SELECT id, qty FROM a_orders",
        "CREATE VIEW a_report AS SELECT id, z_twice(qty) AS twice FROM z_orders",
    ]

    static let routines = [
        "CREATE TABLE items (id INT PRIMARY KEY, name VARCHAR(20))",
        "CREATE TABLE log (m VARCHAR(100))",
        "INSERT INTO items VALUES (1, 'a;b'), (2, 'it''s \\\\'), (3, NULL)",
        "INSERT INTO log VALUES ('one'), ('two')",
        """
        CREATE TRIGGER log_ai AFTER INSERT ON log FOR EACH ROW BEGIN
            SET @berry_last = NEW.m; -- the last one; seen
            DELETE FROM items WHERE id > 0;
        END
        """,
        """
        CREATE PROCEDURE clear_log (IN low INT) BEGIN
            DECLARE found INT DEFAULT 0;
            /* The first;; statement */
            SELECT COUNT(*) INTO found FROM log WHERE m <> ';;';
            IF found >= low THEN
                DELETE FROM log WHERE m <> '';
            END IF;
            DELETE FROM items WHERE id = -1;
        END
        """,
        "CREATE FUNCTION plain_one () RETURNS INT DETERMINISTIC RETURN CASE WHEN 1 THEN 1 ELSE 2 END",
        "SET SESSION sql_mode = 'NO_BACKSLASH_ESCAPES'",
        "CREATE TRIGGER items_bi BEFORE INSERT ON items FOR EACH ROW BEGIN SET NEW.name = CONCAT(NEW.name, 'C:\\'); DELETE FROM log WHERE m <> ''; END",
    ]

    static let routineCatalog: [(part: String, sql: String)] = [
        ("triggers", """
            SELECT TRIGGER_NAME, EVENT_OBJECT_TABLE, EVENT_MANIPULATION, ACTION_TIMING, ACTION_STATEMENT, SQL_MODE
            FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = '%DB%'
            """),
        ("routines", """
            SELECT ROUTINE_NAME, ROUTINE_TYPE, ROUTINE_DEFINITION, SQL_MODE
            FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = '%DB%'
            """),
    ]

    static let catalog: [(part: String, sql: String)] = [
        ("tables", "SELECT TABLE_NAME, TABLE_TYPE, ENGINE, TABLE_COLLATION, TABLE_COMMENT FROM information_schema.TABLES WHERE TABLE_SCHEMA = '%DB%'"),
        ("columns", """
            SELECT TABLE_NAME, ORDINAL_POSITION, COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT, EXTRA, GENERATION_EXPRESSION
            FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = '%DB%'
            """),
        ("indexes", """
            SELECT TABLE_NAME, INDEX_NAME, NON_UNIQUE, SEQ_IN_INDEX, COLUMN_NAME
            FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = '%DB%'
            """),
        ("constraints", "SELECT TABLE_NAME, CONSTRAINT_NAME, CONSTRAINT_TYPE FROM information_schema.TABLE_CONSTRAINTS WHERE TABLE_SCHEMA = '%DB%'"),
        ("foreign keys", """
            SELECT TABLE_NAME, CONSTRAINT_NAME, REFERENCED_TABLE_NAME, DELETE_RULE, UPDATE_RULE
            FROM information_schema.REFERENTIAL_CONSTRAINTS WHERE CONSTRAINT_SCHEMA = '%DB%'
            """),
        ("views", "SELECT TABLE_NAME, VIEW_DEFINITION FROM information_schema.VIEWS WHERE TABLE_SCHEMA = '%DB%'"),
        ("routines", "SELECT ROUTINE_NAME, ROUTINE_DEFINITION FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = '%DB%'"),
    ]
}

// MARK: - SQL Server

private enum SQLServerBackupFixture {
    static let longProcedure = "CREATE PROCEDURE sales.long_text AS SELECT 1 AS n -- "
        + (1...1500).map { "số \($0)" }.joined(separator: " ")

    static let tables = [
        """
        CREATE TABLE customers (
            id int IDENTITY(1, 1) NOT NULL PRIMARY KEY,
            email varchar(200) NOT NULL CONSTRAINT uq_email UNIQUE,
            note nvarchar(max) NULL,
            score decimal(10, 2) NULL CONSTRAINT df_score DEFAULT 1.5,
            joined datetime2(3) NULL DEFAULT SYSUTCDATETIME(),
            CONSTRAINT score_positive CHECK (score >= 0)
        )
        """,
        """
        CREATE TABLE a_orders (
            id bigint IDENTITY(100, 10) NOT NULL,
            customer_id int NOT NULL,
            code char(3) COLLATE Latin1_General_BIN2 NULL DEFAULT 'x;y',
            qty int NOT NULL DEFAULT 2,
            doubled AS (qty * 2) PERSISTED,
            label AS (CONVERT(varchar(20), qty) + ';'),
            at datetime2 NULL, at_offset datetimeoffset(2) NULL, day date NULL, clock time(3) NULL, price money NULL,
            token uniqueidentifier NULL, raw varbinary(8) NULL, ratio float NULL, small real NULL, name nvarchar(50) NULL,
            path hierarchyid NULL, place geography NULL, doc xml NULL, moment datetime NULL,
            version rowversion,
            CONSTRAINT pk_orders PRIMARY KEY NONCLUSTERED (id DESC),
            CONSTRAINT order_customer FOREIGN KEY (customer_id) REFERENCES customers (id) ON DELETE CASCADE ON UPDATE CASCADE
        )
        """,
        "CREATE CLUSTERED INDEX orders_clustered ON a_orders (customer_id, id)",
        "CREATE INDEX orders_code ON a_orders (code DESC, qty) INCLUDE (day, price) WHERE qty > 0",
        "CREATE UNIQUE INDEX orders_doubled ON a_orders (customer_id, doubled) WITH (IGNORE_DUP_KEY = ON, FILLFACTOR = 80)",
        "CREATE TABLE no_rows (a int NULL, b int NULL)",
        "ALTER TABLE no_rows WITH NOCHECK ADD CONSTRAINT loose FOREIGN KEY (a) REFERENCES customers (id)",
        "ALTER TABLE no_rows NOCHECK CONSTRAINT loose",
        "CREATE TABLE [odd.na]]me] ([a.b] int NOT NULL, [order] int NULL)",
        "CREATE TABLE never_filled (id int IDENTITY(5, 5) NOT NULL, v int NULL)",
        "CREATE TABLE emptied (id int IDENTITY(1, 1) NOT NULL, v int NULL)",
        """
        EXEC sp_addextendedproperty N'MS_Description', N'People; who''s who', N'SCHEMA', N'dbo', N'TABLE', N'customers'
        """,
        """
        EXEC sp_addextendedproperty N'MS_Description', N'Free text', N'SCHEMA', N'dbo', N'TABLE', N'customers', N'COLUMN', N'note'
        """,
        """
        INSERT INTO customers (email, note, joined) VALUES
            ('a@example.com', N'It''s; Việt', '2024-03-04T05:06:07.123'), ('b@example.com', NULL, NULL), ('c@example.com', NULL, NULL)
        """,
        """
        INSERT INTO a_orders (customer_id, code, qty, at, at_offset, day, clock, price, token, raw, ratio, small, name, path, place, doc, moment) VALUES
            (1, 'a', 3, '2024-03-04T05:06:07.1234567', '2024-03-04T05:06:07.12+07:00', '2024-02-29', '05:06:07.123', 1234.5678,
             '6F9619FF-8B86-D011-B42D-00C04FC964FF', 0x00FF, 0.1, 0.1, N'Tên',
             '/1/2/', geography::Point(10.5, 106.7, 4326), N'<a b="1">Việt</a>', '2024-03-04T05:06:07.123'),
            (1, 'b', 1, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL),
            (2, 'c', 0, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL)
        """,
        "DELETE FROM customers WHERE id = 3",
        "DELETE FROM a_orders WHERE id = 120",
        "INSERT INTO emptied (v) VALUES (1), (2)",
        "DELETE FROM emptied",
    ]

    static let routines = [
        "CREATE TABLE items (id int NOT NULL PRIMARY KEY, name nvarchar(20) NULL)",
        "CREATE TABLE log (m nvarchar(100) NOT NULL)",
        "CREATE TABLE kept (path nvarchar(100) NOT NULL)",
        "INSERT INTO items VALUES (1, N'a;b'), (2, N'it''s \\'), (3, NULL)",
        "INSERT INTO log VALUES (N'one'), (N'two')",
        "INSERT INTO kept VALUES (N'C:\\')",
        """
        CREATE TRIGGER log_ai ON log AFTER INSERT AS
        BEGIN
            SET NOCOUNT ON;
            DELETE FROM items WHERE id > 0;
            UPDATE kept SET path = N'gone';
        END;
        """,
        """
        -- Clears the log; keeps the items
        CREATE PROCEDURE clear_log @low int AS
        DECLARE @found int = (SELECT COUNT(*) FROM log WHERE m <> N'C:\\');
        /* a comment /* in a comment; */
        GO
        */
        DECLARE @text nvarchar(100) = N'
        GO
        ', @also int = 1;
        SELECT 1 AS [a;]]b], CASE WHEN @low > 0 THEN 1 ELSE 0 END AS n INTO #seen;
        IF @found >= @low
        BEGIN
            DELETE FROM log WHERE m <> N'';
        END;
        DELETE FROM items WHERE id = -1;
        """,
        "CREATE PROCEDURE both AS BEGIN TRAN; DELETE FROM items WHERE id = -1; COMMIT;",
        "CREATE FUNCTION doubled (@n int) RETURNS int AS BEGIN DECLARE @m int; SET @m = @n * 2; RETURN @m; END",
        "CREATE VIEW names AS SELECT name FROM items;",
        "SET QUOTED_IDENTIFIER OFF",
        "CREATE PROCEDURE quoted AS SELECT \"it's; here\" AS a; DELETE FROM items WHERE id = -1;",
    ]

    static let everythingElse = [
        "CREATE SCHEMA sales",
        "CREATE TYPE sales.phone FROM varchar(20) NOT NULL",
        "CREATE TYPE sales.id_list AS TABLE (id int NOT NULL PRIMARY KEY, note nvarchar(10) NULL DEFAULT N'x', CHECK (id > 0))",
        "CREATE SEQUENCE sales.ticket_number AS int START WITH 100 INCREMENT BY 10 MAXVALUE 100000 CYCLE CACHE 5",
        "CREATE FUNCTION sales.label_of (@n int) RETURNS varchar(20) WITH SCHEMABINDING AS BEGIN RETURN 'n' + CONVERT(varchar(10), @n) END",
        """
        CREATE TABLE sales.tickets (
            id int NOT NULL PRIMARY KEY,
            number int NOT NULL DEFAULT (NEXT VALUE FOR sales.ticket_number),
            phone sales.phone,
            label AS (sales.label_of(id))
        )
        """,
        "INSERT INTO sales.tickets (id, phone) VALUES (1, '123'), (2, '456')",
        "CREATE VIEW sales.z_known WITH SCHEMABINDING AS SELECT id, number FROM sales.tickets WHERE id > 0",
        "CREATE UNIQUE CLUSTERED INDEX z_known_id ON sales.z_known (id)",
        "CREATE VIEW sales.a_totals AS SELECT COUNT(*) AS n FROM sales.z_known",
        "CREATE PROCEDURE sales.count_ids @ids sales.id_list READONLY AS SELECT COUNT(*) AS n FROM @ids",
        longProcedure,
        "CREATE TRIGGER sales.quiet ON sales.tickets AFTER INSERT AS SET NOCOUNT ON",
        "DISABLE TRIGGER sales.quiet ON sales.tickets",
        "CREATE SYNONYM sales.all_tickets FOR sales.tickets",
        "CREATE XML SCHEMA COLLECTION sales.ticket_xml AS N'<xsd:schema xmlns:xsd=\"http://www.w3.org/2001/XMLSchema\"><xsd:element name=\"a\"/></xsd:schema>'",
    ]

    /// The text of a name, or a fixed word for one the server made up.
    private static func named(_ alias: String) -> String {
        "CASE WHEN \(alias).is_system_named = 1 THEN '(made up)' ELSE \(alias).name END"
    }

    /// The last value of an identity column is compared where there are rows:
    /// the server keeps none for a table that was only reseeded, and the next
    /// key of that one is tested by adding a row.
    static let catalog: [(part: String, sql: String)] = [
        ("objects", """
            SELECT SCHEMA_NAME(o.schema_id), o.name, o.type FROM sys.objects o
            WHERE o.is_ms_shipped = 0 AND o.type IN ('U', 'V', 'P', 'FN', 'IF', 'TF', 'TR', 'SO', 'SN')
            """),
        ("columns", """
            SELECT OBJECT_NAME(c.object_id), c.column_id, c.name, TYPE_NAME(c.user_type_id), c.max_length, c.precision, c.scale, c.is_nullable,
                   c.collation_name, CONVERT(varchar(40), i.seed_value), CONVERT(varchar(40), i.increment_value),
                   CASE WHEN EXISTS (SELECT 1 FROM sys.partitions p WHERE p.object_id = c.object_id AND p.index_id IN (0, 1) AND p.rows > 0)
                        THEN CONVERT(varchar(40), i.last_value) END,
                   CONVERT(nvarchar(1000), k.definition), k.is_persisted, CONVERT(nvarchar(1000), d.definition), \(named("d"))
            FROM sys.columns c JOIN sys.objects o ON o.object_id = c.object_id AND o.is_ms_shipped = 0
            LEFT JOIN sys.identity_columns i ON i.object_id = c.object_id AND i.column_id = c.column_id
            LEFT JOIN sys.computed_columns k ON k.object_id = c.object_id AND k.column_id = c.column_id
            LEFT JOIN sys.default_constraints d ON d.object_id = c.default_object_id
            WHERE o.type IN ('U', 'V')
            """),
        ("keys", """
            SELECT OBJECT_NAME(k.parent_object_id), k.type, \(named("k")) FROM sys.key_constraints k
            WHERE OBJECTPROPERTY(k.parent_object_id, 'IsUserTable') = 1
            """),
        ("indexes", """
            SELECT OBJECT_NAME(i.object_id), COALESCE(\(named("k")), i.name), i.type_desc, i.is_unique, i.is_primary_key, i.is_unique_constraint,
                   i.ignore_dup_key, i.fill_factor, i.is_disabled, CONVERT(nvarchar(1000), i.filter_definition),
                   c.key_ordinal, c.is_descending_key, c.is_included_column, COL_NAME(c.object_id, c.column_id)
            FROM sys.indexes i JOIN sys.objects o ON o.object_id = i.object_id AND o.is_ms_shipped = 0 AND o.type IN ('U', 'V')
            LEFT JOIN sys.index_columns c ON c.object_id = i.object_id AND c.index_id = i.index_id
            LEFT JOIN sys.key_constraints k ON k.parent_object_id = i.object_id AND k.unique_index_id = i.index_id
            """),
        ("foreign keys", """
            SELECT OBJECT_NAME(f.parent_object_id), \(named("f")), OBJECT_NAME(f.referenced_object_id), f.delete_referential_action_desc,
                   f.update_referential_action_desc, f.is_disabled, f.is_not_trusted, COL_NAME(c.parent_object_id, c.parent_column_id),
                   COL_NAME(c.referenced_object_id, c.referenced_column_id)
            FROM sys.foreign_keys f JOIN sys.foreign_key_columns c ON c.constraint_object_id = f.object_id
            """),
        ("checks", """
            SELECT OBJECT_NAME(k.parent_object_id), \(named("k")), CONVERT(nvarchar(1000), k.definition), k.is_disabled, k.is_not_trusted
            FROM sys.check_constraints k WHERE OBJECTPROPERTY(k.parent_object_id, 'IsUserTable') = 1
            """),
        ("modules", """
            SELECT OBJECT_NAME(m.object_id), LTRIM(RTRIM(CONVERT(nvarchar(2000), m.definition))), m.uses_quoted_identifier, m.uses_ansi_nulls
            FROM sys.sql_modules m
            """),
        ("triggers", "SELECT OBJECT_NAME(parent_id), name, is_disabled FROM sys.triggers WHERE parent_class = 1"),
        ("types", """
            SELECT SCHEMA_NAME(t.schema_id), t.name, TYPE_NAME(t.system_type_id), t.max_length, t.precision, t.scale, t.is_nullable, t.is_table_type
            FROM sys.types t WHERE t.is_user_defined = 1
            """),
        ("table type columns", """
            SELECT t.name, c.name, TYPE_NAME(c.user_type_id), c.max_length, c.is_nullable, OBJECT_DEFINITION(c.default_object_id),
                   (SELECT COUNT(*) FROM sys.check_constraints k WHERE k.parent_object_id = c.object_id),
                   (SELECT COUNT(*) FROM sys.key_constraints k WHERE k.parent_object_id = c.object_id)
            FROM sys.table_types t JOIN sys.columns c ON c.object_id = t.type_table_object_id
            """),
        ("sequences", """
            SELECT SCHEMA_NAME(q.schema_id), q.name, TYPE_NAME(q.user_type_id), CONVERT(varchar(40), q.increment),
                   CONVERT(varchar(40), q.minimum_value), CONVERT(varchar(40), q.maximum_value), q.is_cycling, q.is_cached, q.cache_size
            FROM sys.sequences q
            """),
        ("synonyms", "SELECT SCHEMA_NAME(schema_id), name, base_object_name FROM sys.synonyms"),
        ("extended properties", """
            SELECT OBJECT_NAME(p.major_id), COL_NAME(p.major_id, p.minor_id), p.name, CONVERT(nvarchar(1000), p.value)
            FROM sys.extended_properties p WHERE p.class = 1
            """),
    ]
}
