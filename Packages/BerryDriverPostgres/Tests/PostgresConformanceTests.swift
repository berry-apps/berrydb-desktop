import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverPostgres

/// Runs against a real PostgreSQL from `BERRYDB_TEST_POSTGRES`
/// (see Tests/docker/compose.yml); skipped when the env var is unset.
@Suite("Postgres driver conformance", .enabled(if: TestServer.postgres != nil))
struct PostgresConformanceTests {
    private var harness: DriverConformance {
        DriverConformance {
            let server = TestServer.postgres!
            return try await PostgresDriverConnection(config: ConnectionConfig(
                driver: .postgres,
                name: "test",
                host: server.host,
                port: server.port,
                username: server.username,
                password: server.password,
                database: server.database
            ))
        }
    }

    private func rowsAffected(_ events: AsyncThrowingStream<ResultEvent, Error>) async throws -> [Int64?] {
        var counts: [Int64?] = []
        for try await event in events {
            if case .complete(let stats) = event { counts.append(stats.rowsAffected) }
        }
        return counts
    }

    /// The protocol ends a statement at its first null character.
    @Test func aStatementWithANullCharacterIsRefused() async throws {
        let connection = try await harness.makeConnection()
        try await rows("CREATE TEMP TABLE berry_whole (id int, v int)", on: connection)
        try await rows("INSERT INTO berry_whole VALUES (1, 0), (2, 0)", on: connection)
        let update = "UPDATE berry_whole SET v = 1\u{0} WHERE id = 1"
        await #expect(throws: DriverError.self) { try await rows(update, on: connection) }
        let counting = try #require(connection as? any AffectedRowCounting)
        await #expect(throws: DriverError.self) { _ = try await rowsAffected(counting.executeCountingRows(update, in: nil)) }
        #expect(try await rows("SELECT sum(v)::int FROM berry_whole", on: connection) == [[.int(0)]])
        await connection.close()
    }

    /// `execute` leaves the count out; asked for it, the connection takes it
    /// from the command tag, and an error comes as it does from `execute`.
    @Test func executeCountingRowsReportsCommandTag() async throws {
        let connection = try await harness.makeConnection()
        for try await _ in connection.execute("CREATE TEMP TABLE berry_counted (id int PRIMARY KEY, v text)") {}
        let counting = try #require(connection as? any AffectedRowCounting)
        for (sql, expected) in [
            ("INSERT INTO berry_counted VALUES (1, 'a'), (2, 'a'), (3, 'b')", 3), ("UPDATE berry_counted SET v = v", 3),
            ("UPDATE berry_counted SET v = 'c' WHERE v = 'gone'", 0), ("DELETE FROM berry_counted WHERE v = 'a'", 2),
        ] as [(String, Int64)] {
            #expect(try await rowsAffected(counting.executeCountingRows(sql, in: nil)) == [expected], "\(sql)")
        }
        #expect(try await rowsAffected(counting.executeCountingRows("SET TimeZone = 'UTC'", in: nil)) == [nil])
        await #expect(throws: DriverError.self) {
            _ = try await rowsAffected(counting.executeCountingRows("UPDATE berry_counted SET id = 'x'", in: nil))
        }
        #expect(try await rowsAffected(counting.executeCountingRows("DELETE FROM berry_counted", in: nil)) == [1])
        await connection.close()
    }

    /// A `numeric` reads as the server prints it: with the zeros at its end,
    /// and where `Decimal` cannot hold it.
    @Test func numericReadsAsTheServerPrintsIt() async throws {
        let connection = try await harness.makeConnection()
        for value in [
            "1.50", "0", "0.00", "-100", "10000.0000", "0.000012", "-7.0001", "99999999.9", "1234567890123456789012345678901234.50",
            "'NaN'", "'Infinity'", "'-Infinity'", "1e1000", "-1e-1000", "1e131071", "12345678901234567890123456789012345678901.50",
            "-0.0001234567890123456789012345678901234567890123", "1e200 + 0.5",
        ] {
            var rows: [[BerryValue]] = []
            for try await event in connection.execute("SELECT v, v::text FROM (SELECT (\(value))::numeric AS v) t") {
                if case .rows(let batch) = event { rows += batch }
            }
            let row = try #require(rows.first)
            #expect(row[0] == row[1].displayString.map(BerryValue.decimal), "\(value)")
        }
        await connection.close()
    }

    @Test func typeRoundTrip() async throws {
        try await harness.checkRoundTrip(
            setup: [
                """
                CREATE TEMP TABLE berry_types (
                    b bool, i2 smallint, i8 bigint, f8 float8,
                    num numeric(12,4), t text, bin bytea, u uuid,
                    ts timestamptz, j jsonb, n text
                )
                """,
                """
                INSERT INTO berry_types VALUES (
                    true, 7, 9007199254740993, 2.5,
                    '12345.6789', 'xin chào', '\\xdeadbeef',
                    'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11',
                    '2026-01-02T03:04:05Z', '{"k": 1}', NULL
                )
                """,
            ],
            select: "SELECT * FROM berry_types",
            expectedColumnCount: 11
        ) { row in
            guard case .bool(true) = row[0] else { throw ConformanceFailure("bool: \(row[0])") }
            guard case .int(7) = row[1] else { throw ConformanceFailure("smallint: \(row[1])") }
            // Value above 2^53 — must survive without Double round-trip loss.
            guard case .int(9_007_199_254_740_993) = row[2] else {
                throw ConformanceFailure("bigint: \(row[2])")
            }
            guard case .double(2.5) = row[3] else { throw ConformanceFailure("float8: \(row[3])") }
            guard case .decimal(let dec) = row[4], dec.contains("12345.6789") else {
                throw ConformanceFailure("numeric must stay verbatim: \(row[4])")
            }
            guard case .text("xin chào") = row[5] else { throw ConformanceFailure("text: \(row[5])") }
            guard case .bytes(Data([0xDE, 0xAD, 0xBE, 0xEF])) = row[6] else {
                throw ConformanceFailure("bytea: \(row[6])")
            }
            guard case .uuid = row[7] else { throw ConformanceFailure("uuid: \(row[7])") }
            guard case .timestamp(_, hasTimezone: true) = row[8] else {
                throw ConformanceFailure("timestamptz: \(row[8])")
            }
            guard case .json = row[9] else { throw ConformanceFailure("jsonb: \(row[9])") }
            guard case .null = row[10] else { throw ConformanceFailure("null: \(row[10])") }
        }
    }

    @Test func streamsInBatches() async throws {
        try await harness.checkStreaming(
            setup: [],
            select: "SELECT g AS id, 'row-' || g AS name FROM generate_series(1, 10000) g",
            expectedRows: 10_000
        )
    }

    @Test func backendPIDIsAvailableForCancel() async throws {
 // Precondition of the cancel path: the pid must be captured
        // right after connect, otherwise cancelCurrentQuery is a silent no-op.
        let conn = try await harness.makeConnection() as! PostgresDriverConnection
        #expect(conn.debugBackendPID != nil)
        await conn.close()
    }

    @Test func cancelViaBackendCancel() async throws {
        try await harness.checkCancel(
            // pg_sleep is cheap on the server and returns error 57014 when
            // cancelled — deterministic and fast for the suite.
            heavyQuery: "SELECT pg_sleep(60)",
            probeQuery: "SELECT 1"
        )
    }

    @Test func classifiesSQLErrors() async throws {
        try await harness.checkErrorClassification(
            badQuery: "SELECT * FROM berry_khong_ton_tai",
            probeQuery: "SELECT 1"
        )
    }

    // A freshly filled table has no estimate until ANALYZE or autovacuum has
    // read it, so ANALYZE runs here.
    @Test func tableStatsReflectsRowsSizeAndComment() async throws {
        let conn = try await harness.makeConnection()
        defer { Task { await conn.close() } }
        let name = "berry_conf_stats_\(String(UUID().uuidString.prefix(8)).lowercased())"

        try await harness.exec(conn, [
            "CREATE TABLE \(name) (id bigint PRIMARY KEY, name text)",
            "INSERT INTO \(name) VALUES (1, 'a'), (2, 'b'), (3, 'c')",
            "ANALYZE \(name)",
            "COMMENT ON TABLE \(name) IS 'quick-info test table'",
        ])
        do {
            let stats = try await conn.introspector.tableStats(TableRef(database: "public", name: name))
            #expect(stats.estimatedRowCount == 3)
            let size = try #require(stats.sizeBytes)
            #expect(size > 0)
            #expect(stats.engine == nil) // Postgres has no storage-engine concept
            #expect(stats.comment == "quick-info test table")
        } catch {
            _ = try? await harness.exec(conn, ["DROP TABLE \(name)"])
            throw error
        }
        try await harness.exec(conn, ["DROP TABLE \(name)"])
    }

    /// The estimate comes from the table itself: `pg_stat_user_tables` leaves
    /// out the tables of the system. A view stores no rows.
    @Test func theEstimateIsThatOfATable() async throws {
        let conn = try await harness.makeConnection()
        defer { Task { await conn.close() } }
        let table = try await conn.introspector.tableStats(TableRef(database: "pg_catalog", name: "pg_class"))
        #expect(table.estimatedRowCount != nil)
        let view = try await conn.introspector.tableStats(TableRef(database: "pg_catalog", name: "pg_tables"))
        #expect(view.estimatedRowCount == nil)
    }

    /// Loses the counters of a table with `count` rows, as a reset, a crash or
    /// a start from a base backup does. A session reports what it inserted
    /// with a delay (https://www.postgresql.org/docs/current/monitoring-stats.html),
    /// and a report after the reset would bring the rows back.
    private func loseCounters(of table: String, holding count: Int64, on conn: any DriverConnection) async throws {
        let counter = "SELECT pg_stat_get_live_tuples('\(table)'::regclass)"
        try await harness.exec(conn, ["SELECT pg_stat_force_next_flush()"])
        #expect(try await rows(counter, on: conn) == [[.int(count)]])
        try await harness.exec(conn, ["SELECT pg_stat_reset_single_table_counters('\(table)'::regclass)"])
        #expect(try await rows(counter, on: conn) == [[.int(0)]])
    }

    /// Without autovacuum, which could analyze the table meanwhile.
    @Test func theRowsOfATableWithoutStatisticsAreNotKnown() async throws {
        let conn = try await harness.makeConnection()
        let name = "berry_conf_fresh_\(String(UUID().uuidString.prefix(8)).lowercased())"
        let ref = TableRef(database: "public", name: name)
        do {
            try await harness.exec(conn, ["CREATE TABLE \(name) (id bigint) WITH (autovacuum_enabled = false)"])
            let fresh = try await conn.introspector.tableStats(ref)
            #expect(fresh.estimatedRowCount == 0)
            #expect(fresh.rowEvidence == Evidence(count: .exact, source: .emptyStorage))

            // Filled and never analyzed.
            try await harness.exec(conn, ["INSERT INTO \(name) VALUES (1), (2), (3)"])
            #expect(try await conn.introspector.tableStats(ref).estimatedRowCount == nil)

            try await loseCounters(of: name, holding: 3, on: conn)
            let filled = try await conn.introspector.tableStats(ref)
            #expect(filled.estimatedRowCount == nil)
            #expect(try #require(filled.sizeBytes) > 0)

            try await harness.exec(conn, ["ANALYZE \(name)"])
            #expect(try await conn.introspector.tableStats(ref).estimatedRowCount == 3)

            // Emptied, with the pages of the old rows still in its file.
            try await harness.exec(conn, ["DELETE FROM \(name)", "ANALYZE \(name)"])
            let emptied = try await conn.introspector.tableStats(ref)
            #expect(emptied.estimatedRowCount == 0)
            #expect(emptied.rowEvidence.count == .estimate)
            #expect(try #require(emptied.sizeBytes) > 0)
        } catch {
            _ = try? await harness.exec(conn, ["DROP TABLE IF EXISTS \(name)"])
            await conn.close()
            throw error
        }
        try await harness.exec(conn, ["DROP TABLE \(name)"])
        await conn.close()
    }

    /// One partition without statistics leaves the sum unknown, and an empty
    /// one adds nothing.
    @Test func oneUnknownPartitionMakesTheRowsOfTheTableUnknown() async throws {
        let conn = try await harness.makeConnection()
        let name = "berry_conf_partial_\(String(UUID().uuidString.prefix(8)).lowercased())"
        let ref = TableRef(database: "public", name: name)
        do {
            try await harness.exec(conn, ["CREATE TABLE \(name) (id bigint) PARTITION BY RANGE (id)"])
            for (part, range) in [("a", "FROM (0) TO (100)"), ("b", "FROM (100) TO (200)"), ("c", "FROM (200) TO (300)")] {
                try await harness.exec(conn, [
                    "CREATE TABLE \(name)_\(part) PARTITION OF \(name) FOR VALUES \(range) WITH (autovacuum_enabled = false)",
                ])
            }
            let empty = try await conn.introspector.tableStats(ref)
            #expect(empty.estimatedRowCount == 0)
            #expect(empty.rowEvidence.count == .exact)

            try await harness.exec(conn, ["INSERT INTO \(name) VALUES (1), (2), (101)", "ANALYZE \(name)_a"])
            try await loseCounters(of: "\(name)_b", holding: 1, on: conn)
            #expect(try await conn.introspector.tableStats(ref).estimatedRowCount == nil)

            try await harness.exec(conn, ["ANALYZE \(name)_b"])
            #expect(try await conn.introspector.tableStats(ref).estimatedRowCount == 3)
        } catch {
            _ = try? await harness.exec(conn, ["DROP TABLE IF EXISTS \(name)"])
            await conn.close()
            throw error
        }
        try await harness.exec(conn, ["DROP TABLE \(name)"])
        await conn.close()
    }

    /// A foreign table has no file here, and its size of 0 does not mean that
    /// it is empty. A wrapper without a handler is enough to create one.
    @Test func aForeignPartitionIsNotTakenForAnEmptyOne() async throws {
        let conn = try await harness.makeConnection()
        let name = "berry_conf_foreign_\(String(UUID().uuidString.prefix(8)).lowercased())"
        let clean = ["DROP TABLE IF EXISTS \(name)", "DROP FOREIGN DATA WRAPPER IF EXISTS \(name) CASCADE"]
        do {
            try await harness.exec(conn, [
                "CREATE FOREIGN DATA WRAPPER \(name)",
                "CREATE SERVER \(name) FOREIGN DATA WRAPPER \(name)",
                "CREATE TABLE \(name) (id bigint) PARTITION BY RANGE (id)",
                "CREATE FOREIGN TABLE \(name)_a PARTITION OF \(name) FOR VALUES FROM (0) TO (100) SERVER \(name)",
            ])
            let stats = try await conn.introspector.tableStats(TableRef(database: "public", name: name))
            #expect(stats.partitionCount == 1)
            #expect(stats.estimatedRowCount == nil)
        } catch {
            _ = try? await harness.exec(conn, clean)
            await conn.close()
            throw error
        }
        try await harness.exec(conn, clean)
        await conn.close()
    }

    /// The parent holds no rows. Its numbers are those of the partitions, and
    /// of the partitions of these.
    @Test func thePartitionsOfATableAreCountedTogether() async throws {
        let conn = try await harness.makeConnection()
        let name = "berry_conf_parts_\(String(UUID().uuidString.prefix(8)).lowercased())"
        let ref = TableRef(database: "public", name: name)
        do {
            try await harness.exec(conn, ["CREATE TABLE \(name) (id bigint, name text) PARTITION BY RANGE (id)"])
            let empty = try await conn.introspector.tableStats(ref)
            #expect(empty.partitionCount == 0)
            #expect(empty.estimatedRowCount == 0)
            #expect(empty.rowEvidence == Evidence(count: .exact, source: .emptyStorage))

            try await harness.exec(conn, [
                "CREATE TABLE \(name)_a PARTITION OF \(name) FOR VALUES FROM (0) TO (100)",
                "CREATE TABLE \(name)_b PARTITION OF \(name) FOR VALUES FROM (100) TO (200) PARTITION BY RANGE (id)",
                "CREATE TABLE \(name)_b1 PARTITION OF \(name)_b FOR VALUES FROM (100) TO (150)",
                "INSERT INTO \(name) SELECT i, 'row ' || i FROM generate_series(1, 120) i",
                "ANALYZE \(name)_a",
                "ANALYZE \(name)_b1",
            ])
            let stats = try await conn.introspector.tableStats(ref)
            #expect(stats.partitionCount == 2)
            #expect(stats.estimatedRowCount == 120)
            var parts: Int64 = 0
            for part in ["_a", "_b1"] {
                let one = try await conn.introspector.tableStats(TableRef(database: "public", name: name + part))
                #expect(one.partitionCount == nil)
                parts += try #require(one.sizeBytes)
            }
            #expect(parts > 0)
            #expect(stats.sizeBytes == parts)
        } catch {
            _ = try? await harness.exec(conn, ["DROP TABLE IF EXISTS \(name)"])
            await conn.close()
            throw error
        }
        try await harness.exec(conn, ["DROP TABLE \(name)"])
        await conn.close()
    }

    /// A table that others inherit from is not partitioned: its children are
    /// tables of their own.
    @Test func theChildrenOfAnOrdinaryTableAreNotCounted() async throws {
        let conn = try await harness.makeConnection()
        let name = "berry_conf_parent_\(String(UUID().uuidString.prefix(8)).lowercased())"
        do {
            try await harness.exec(conn, [
                "CREATE TABLE \(name) (id bigint)",
                "CREATE TABLE \(name)_child () INHERITS (\(name))",
                "INSERT INTO \(name) VALUES (1)",
                "INSERT INTO \(name)_child SELECT i FROM generate_series(2, 2000) i",
                "ANALYZE \(name)",
                "ANALYZE \(name)_child",
            ])
            let stats = try await conn.introspector.tableStats(TableRef(database: "public", name: name))
            let child = try await conn.introspector.tableStats(TableRef(database: "public", name: name + "_child"))
            #expect(stats.partitionCount == nil)
            #expect(stats.estimatedRowCount == 1)
            let size = try #require(stats.sizeBytes), childSize = try #require(child.sizeBytes)
            #expect(size > 0 && size < childSize)
        } catch {
            _ = try? await harness.exec(conn, ["DROP TABLE IF EXISTS \(name) CASCADE"])
            await conn.close()
            throw error
        }
        try await harness.exec(conn, ["DROP TABLE \(name) CASCADE"])
        await conn.close()
    }

    // A PascalCase / reserved-word table (quoted) must introspect too — regclass
    // downcases unquoted identifiers, so this used to fail with "relation does
    // not exist", leaving editing disabled (no PK detected).
    @Test func introspectsPascalCaseTable() async throws {
        let conn = try await harness.makeConnection()
        defer { Task { await conn.close() } }
        let name = "Berry_Conf_User_\(String(UUID().uuidString.prefix(6)))"

        try await harness.exec(conn, [
            #"CREATE TABLE "\#(name)" (id bigint PRIMARY KEY, "fullName" text)"#,
        ])
        do {
            let detail = try await conn.introspector.tableDetail(
                TableRef(database: "public", name: name)
            )
            #expect(detail.columns.map(\.name) == ["id", "fullName"])
            #expect(detail.columns[0].isPrimaryKey)
        } catch {
            _ = try? await harness.exec(conn, [#"DROP TABLE "\#(name)""#])
            throw error
        }
        try await harness.exec(conn, [#"DROP TABLE "\#(name)""#])
    }

    @Test func introspectsSchema() async throws {
        let conn = try await harness.makeConnection()
        defer { Task { await conn.close() } }
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        let parent = "berry_conf_parent_\(suffix)"
        let child = "berry_conf_child_\(suffix)"

        try await harness.exec(conn, [
            "CREATE TABLE \(parent) (id bigint PRIMARY KEY, email text NOT NULL UNIQUE)",
            "CREATE TABLE \(child) (id bigint PRIMARY KEY, parent_id bigint REFERENCES \(parent)(id))",
        ])
        do {
            let introspector = conn.introspector
            let objects = try await introspector.objects(in: "public")
            #expect(objects.contains { $0.name == parent && $0.kind == .table })

            let detail = try await introspector.tableDetail(TableRef(database: "public", name: parent))
            #expect(detail.columns.map(\.name) == ["id", "email"])
            #expect(detail.columns[0].isPrimaryKey)
            #expect(!detail.columns[1].isNullable)
            #expect(detail.indexes.contains { $0.isUnique && $0.columns == ["email"] })

            let childDetail = try await introspector.tableDetail(TableRef(database: "public", name: child))
            #expect(childDetail.foreignKeys == [
                ForeignKeyInfo(
                    column: "parent_id", referencedSchema: "public", referencedTable: parent, referencedColumn: "id",
                    onDelete: .noAction, onUpdate: .noAction
                )
            ])

            let ddl = try await introspector.ddl(of: SchemaObject(kind: .table, name: parent, database: "public"))
            #expect(ddl.contains("CREATE TABLE"))
            #expect(ddl.contains("PRIMARY KEY"))
        } catch {
            _ = try? await harness.exec(conn, ["DROP TABLE \(child)", "DROP TABLE \(parent)"])
            throw error
        }
        try await harness.exec(conn, ["DROP TABLE \(child)", "DROP TABLE \(parent)"])
    }

 // functions, procedures and triggers surface in the object tree.
    @Test func introspectsRoutinesAndTriggers() async throws {
        let conn = try await harness.makeConnection()
        defer { Task { await conn.close() } }
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        let fn = "berry_fn_\(suffix)"
        let tfn = "berry_tfn_\(suffix)"
        let tab = "berry_ttab_\(suffix)"
        let trg = "berry_trg_\(suffix)"

        try await harness.exec(conn, [
            "CREATE FUNCTION \(fn)(a integer) RETURNS integer LANGUAGE sql AS 'SELECT a + 1'",
            "CREATE FUNCTION \(tfn)() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NEW; END; $$",
            "CREATE TABLE \(tab) (id integer)",
            "CREATE TRIGGER \(trg) BEFORE INSERT ON \(tab) FOR EACH ROW EXECUTE FUNCTION \(tfn)()",
        ])
        func cleanup() async {
            _ = try? await harness.exec(conn, [
                "DROP TABLE \(tab)", "DROP FUNCTION \(tfn)()",
                "DROP FUNCTION \(fn)(integer)",
            ])
        }
        do {
            let introspector = conn.introspector
            let objects = try await introspector.objects(in: "public")

            let function = try #require(objects.first {
                $0.kind == .function && $0.name.hasPrefix(fn)
            })
            let functionDDL = try await introspector.ddl(of: function)
            #expect(functionDDL.contains("FUNCTION"))

            let trigger = try #require(objects.first {
                $0.kind == .trigger && $0.name == trg
            })
            let triggerDDL = try await introspector.ddl(of: trigger)
            #expect(triggerDDL.contains("CREATE TRIGGER \(trg)"))
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    @Test func processListRunsAndKillGuardsID() async throws {
        let dialect = PostgresDialect()
 // The kill statement only accepts a numeric pid.
        #expect(dialect.killSessionSQL(id: "123") == "SELECT pg_terminate_backend(123)")
        #expect(dialect.killSessionSQL(id: "1; DROP TABLE x") == nil)
        #expect(dialect.killSessionSQL(id: "") == nil)

        let conn = try await harness.makeConnection()
        defer { Task { await conn.close() } }
        let sql = try #require(dialect.processListSQL())
        let result = try await harness.drain(conn.execute(sql))
        // Normalized columns include pid (the kill target).
        #expect(result.columns.map(\.name).contains("pid"))
    }

    @Test func userManagementCreatesListsGrantsAndDropsARealRole() async throws {
        let dialect = PostgresDialect()
        let conn = try await harness.makeConnection()
        defer { Task { await conn.close() } }
        let username = "berry_ti03_test_user"

        // Defensive cleanup first — a prior failed run may have left the role behind.
        try? await harness.exec(conn, [try #require(dialect.dropUserSQL(username: username, host: nil))])

        func cleanup() async {
            try? await harness.exec(conn, [dialect.dropUserSQL(username: username, host: nil)!])
        }

        do {
            let create = try #require(dialect.createUserSQL(username: username, password: "s3cret!", host: nil))
            try await harness.exec(conn, [create])

            let listSQL = "SELECT rolname FROM pg_roles"
            let listed = try await harness.drain(conn.execute(listSQL))
            #expect(listed.rows.contains { row in
                if case .text(username) = row[0] { return true }
                return false
            }, "newly created role must be in pg_roles")

            let grant = try #require(dialect.grantSQL(
                privilege: "CONNECT", on: "berrydb_test", to: username, host: nil
            ))
            try await harness.exec(conn, [grant])

            let grantsSQL = try #require(dialect.listGrantsSQL(for: username, host: nil))
            let grants = try await harness.drain(conn.execute(grantsSQL))
            #expect(grants.rows.contains { row in
                guard case .text("berrydb_test") = row[0], case .text("CONNECT") = row[1] else { return false }
                return true
            }, "granted CONNECT privilege must show up in listGrantsSQL")

            let revoke = try #require(dialect.revokeSQL(
                privilege: "CONNECT", on: "berrydb_test", from: username, host: nil
            ))
            try await harness.exec(conn, [revoke])
            let afterRevoke = try await harness.drain(conn.execute(grantsSQL))
            #expect(!afterRevoke.rows.contains { row in
                guard case .text("berrydb_test") = row[0], case .text("CONNECT") = row[1] else { return false }
                return true
            }, "revoked privilege must no longer show up in listGrantsSQL")

            let alterPassword = try #require(
                dialect.alterUserPasswordSQL(username: username, password: "new-s3cret!", host: nil)
            )
            try await harness.exec(conn, [alterPassword])

            let drop = try #require(dialect.dropUserSQL(username: username, host: nil))
            try await harness.exec(conn, [drop])
            let afterDrop = try await harness.drain(conn.execute(listSQL))
            #expect(!afterDrop.rows.contains { row in
                if case .text(username) = row[0] { return true }
                return false
            }, "dropped role must be gone from pg_roles")
        } catch {
            await cleanup()
            throw error
        }
    }

    @Test func multiSchemaSameTableNameIsolation() async throws {
        let conn = try await harness.makeConnection()
        defer { Task { await conn.close() } }
        let s1 = "berry_s1_\(String(UUID().uuidString.prefix(6)).lowercased())"
        let s2 = "berry_s2_\(String(UUID().uuidString.prefix(6)).lowercased())"

        try await harness.exec(conn, [
            "CREATE SCHEMA \(s1)",
            "CREATE TABLE \(s1).items (id bigint PRIMARY KEY, name text NOT NULL, price numeric(10,2) NOT NULL)",
            "INSERT INTO \(s1).items VALUES (1, 'Widget', 19.99)",
            "CREATE SCHEMA \(s2)",
            "CREATE TABLE \(s2).items (id bigint PRIMARY KEY, sku text NOT NULL, quantity int NOT NULL, is_active bool NOT NULL, details jsonb)",
            "INSERT INTO \(s2).items VALUES (1, 'SKU-99', 100, true, '{\"color\": \"red\"}')",
            "CREATE TABLE \(s2).orders (id bigint PRIMARY KEY, item_id bigint REFERENCES \(s2).items(id))",
            "INSERT INTO \(s2).orders VALUES (101, 1)"
        ])

        func cleanup() async {
            _ = try? await harness.exec(conn, [
                "DROP SCHEMA \(s2) CASCADE",
                "DROP SCHEMA \(s1) CASCADE"
            ])
        }

        do {
            let introspector = conn.introspector

            // 1. Objects listing returns both schemas
            let objects = try await introspector.objects(in: nil)
            let s1Item = try #require(objects.first { $0.database == s1 && $0.name == "items" })
            let s2Item = try #require(objects.first { $0.database == s2 && $0.name == "items" })
            #expect(s1Item.id != s2Item.id)

            // 2. Column shapes are strictly isolated
            let s1Detail = try await introspector.tableDetail(TableRef(database: s1, name: "items"))
            #expect(s1Detail.columns.map(\.name) == ["id", "name", "price"])

            let s2Detail = try await introspector.tableDetail(TableRef(database: s2, name: "items"))
            #expect(s2Detail.columns.map(\.name) == ["id", "sku", "quantity", "is_active", "details"])

            // 3. Execution (selectAll) retrieves s2's columns without fallback to s1
            let s2Stream = conn.execute(PostgresDialect().selectAll(from: TableRef(database: s2, name: "items"), limit: 10))
            let s2Result = try await harness.drain(s2Stream)
            #expect(s2Result.columns.map(\.name) == ["id", "sku", "quantity", "is_active", "details"])

            // 4. Foreign key reflects exact referenced schema
            let orderDetail = try await introspector.tableDetail(TableRef(database: s2, name: "orders"))
            let fk = try #require(orderDetail.foreignKeys.first)
            #expect(fk.referencedSchema == s2)
            #expect(fk.referencedTable == "items")
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    /// The time is that of the last ANALYZE or VACUUM. Of a partitioned table
    /// it is known only when that of every partition with rows is.
    @Test func theEstimateSaysWhenItWasRefreshed() async throws {
        let conn = try await harness.makeConnection()
        let name = "berry_conf_refreshed_\(String(UUID().uuidString.prefix(8)).lowercased())"
        let ref = TableRef(database: "public", name: name)
        do {
            try await harness.exec(conn, ["CREATE TABLE \(name) (id bigint) PARTITION BY RANGE (id)"])
            for (part, range) in [("a", "FROM (0) TO (100)"), ("b", "FROM (100) TO (200)"), ("c", "FROM (200) TO (300)")] {
                try await harness.exec(conn, [
                    "CREATE TABLE \(name)_\(part) PARTITION OF \(name) FOR VALUES \(range) WITH (autovacuum_enabled = false)",
                ])
            }
            try await harness.exec(conn, ["INSERT INTO \(name) VALUES (1), (101)", "ANALYZE \(name)_a"])
            let partly = try await conn.introspector.tableStats(ref).rowEvidence
            #expect(partly.source == .statistics(.notGiven))

            // Nothing is in the third one.
            try await harness.exec(conn, ["VACUUM \(name)_b"])
            let whole = try await conn.introspector.tableStats(ref).rowEvidence
            #expect(whole.count == .estimate)
            #expect(whole.refreshCommand == "ANALYZE")
            guard case .statistics(.refreshed(let refreshed))? = whole.source else {
                throw DriverError.queryFailed(message: "no time in \(whole)", code: nil)
            }
            // The clocks of the two machines need not agree to the second.
            #expect(abs(refreshed.timeIntervalSinceNow) < 3_600)
        } catch {
            _ = try? await harness.exec(conn, ["DROP TABLE IF EXISTS \(name)"])
            await conn.close()
            throw error
        }
        try await harness.exec(conn, ["DROP TABLE \(name)"])
        await conn.close()
    }
}
