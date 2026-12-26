import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// The snapshot each server gives, while another client adds an order with
/// its line and the user has a transaction open.
@Suite("Backup of one moment on a server", .serialized, .enabled(if: !BackupRoundTrip.servers.isEmpty))
struct BackupMomentServerTests {
    @Test(arguments: TestServer.postgresFamily)
    func postgres(server: TestServer) async throws {
        try await BackupMoment.check(.postgres, server, expected: BackupReading(holdsTables: true))
    }

    @Test(arguments: TestServer.mysqlFamily)
    func mysql(server: TestServer) async throws {
        try await BackupMoment.check(
            .mysql, server, extra: ["CREATE TABLE notes (id int PRIMARY KEY) ENGINE=MyISAM"],
            expected: BackupReading(withoutTransactions: ["notes"])
        )
    }

    @Test(arguments: TestServer.postgresFamily, ["TRUNCATE TABLE a_lines", "ALTER TABLE a_lines ALTER COLUMN order_id TYPE bigint"])
    func aTableEmptiedMeanwhileInPostgres(server: TestServer, change: String) async throws {
        try await BackupMoment.emptyATable(.postgres, server, patience: "SET lock_timeout = '500ms'", change: change)
    }

    @Test(arguments: TestServer.mysqlFamily, [
        "TRUNCATE TABLE a_lines", "ALTER TABLE a_lines FORCE", "ALTER TABLE a_parts TRUNCATE PARTITION ALL",
    ])
    func aTableEmptiedMeanwhileInMySQL(server: TestServer, change: String) async throws {
        try await BackupMoment.emptyATable(
            .mysql, server, patience: "SET SESSION lock_wait_timeout = 1", change: change,
            extra: ["CREATE TABLE a_parts (id int NOT NULL PRIMARY KEY) PARTITION BY HASH (id) PARTITIONS 2", "INSERT INTO a_parts VALUES (1)"]
        )
    }

    /// Another session changes a table. The backup says so and does not wait
    /// for hours; one without that table goes on.
    @Test(arguments: TestServer.postgresFamily)
    func aLockedTableIsNamedAsTheReason(server: TestServer) async throws {
        try await BackupRoundTrip.run(.postgres, server, setup: BackupMoment.shop, copy: { source, _ in
            let manager = ConnectionManager()
            let other = try await manager.open(source.config)
            for sql in ["BEGIN", "LOCK TABLE a_lines IN ACCESS EXCLUSIVE MODE"] { _ = try await BackupRoundTrip.rows(sql, on: other) }
            do {
                let own = try await BackupConnection.open(for: source, lockWait: "200ms")
                await BackupConnection.end(own.session).value
                Issue.record("opened")
            } catch BackupConnectionError.tableLocked {}
            let orders = SchemaObject(kind: .table, name: "orders", database: "public")
            let own = try await BackupConnection.open(for: source, objects: [orders], lockWait: "200ms")
            #expect(own.reading == BackupReading(holdsTables: true))
            await BackupConnection.end(own.session).value
            await manager.close(other.id)
            return ""
        }) { _ in }
    }

    /// The server ends the connection of the backup.
    @Test(arguments: TestServer.postgresFamily)
    func aLostConnectionLeavesNoFile(server: TestServer) async throws {
        try await BackupRoundTrip.run(.postgres, server, setup: BackupMoment.shop, copy: { source, _ in
            let own = try await BackupConnection.open(for: source)
            let ended = try await BackupRoundTrip.rows(
                "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'BerryDB backup' AND datname = current_database()",
                on: source
            )
            #expect(ended == [[.bool(true)]])
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-lost-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            await #expect(throws: (any Error).self) {
                try await BackupService.backupSQL(session: own.session, to: folder.appendingPathComponent("shop.sql"), reading: own.reading)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
            BackupConnection.end(own.session)
            return ""
        }) { _ in }
    }
}

@Suite("Backup of one moment on SQL Server", .serialized, .enabled(if: !TestServer.sqlServerFamily.isEmpty))
struct SQLServerBackupMomentTests {
    @Test(arguments: TestServer.sqlServerFamily)
    func aDatabaseThatAllowsSnapshots(server: TestServer) async throws {
        try await BackupMoment.check(.sqlserver, server, extra: ["ALTER DATABASE CURRENT SET ALLOW_SNAPSHOT_ISOLATION ON"])
    }

    @Test(arguments: TestServer.sqlServerFamily, ["TRUNCATE TABLE a_lines", "ALTER TABLE a_lines REBUILD"])
    func aTableEmptiedMeanwhile(server: TestServer, change: String) async throws {
        try await BackupMoment.emptyATable(
            .sqlserver, server, patience: "SET LOCK_TIMEOUT 500", change: change,
            extra: ["ALTER DATABASE CURRENT SET ALLOW_SNAPSHOT_ISOLATION ON"]
        )
    }

    /// The setting stays as it is, and a snapshot that was promised is not
    /// replaced by less.
    @Test(arguments: TestServer.sqlServerFamily)
    func aDatabaseThatDoesNot(server: TestServer) async throws {
        try await BackupRoundTrip.run(.sqlserver, server, setup: BackupMoment.shop, copy: { source, empty in
            let reading = try await BackupService.reading(of: source)
            #expect(reading == BackupReading(oneByOne: .snapshotIsolationOff))
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-moment-\(UUID().uuidString).sql")
            defer { try? FileManager.default.removeItem(at: file) }
            await #expect(throws: BackupConnectionError.self) {
                try await BackupService.backUp(source, way: .ownConnection(promised: BackupReading()), to: file)
            }
            #expect(!FileManager.default.fileExists(atPath: file.path))
            try await BackupService.backUp(source, way: .ownConnection(promised: reading), to: file)
            #expect(try await SQLScriptRunner.run(file, on: empty, options: .restore(on: empty)).isComplete)
            return try String(contentsOf: file, encoding: .utf8)
        }) { trip in
            #expect(trip.text.contains("consistency=none"))
            let state = try await trip.source("SELECT CONVERT(int, snapshot_isolation_state) FROM sys.databases WHERE database_id = DB_ID()")
            #expect(state == [[.int(0)]])
        }
    }
}

private enum BackupMoment {
    static let shop = [
        "CREATE TABLE orders (id int NOT NULL PRIMARY KEY, code varchar(20))",
        "CREATE TABLE a_lines (id int NOT NULL PRIMARY KEY, order_id int NOT NULL, FOREIGN KEY (order_id) REFERENCES orders (id))",
        "INSERT INTO orders VALUES (1, 'first')", "INSERT INTO a_lines VALUES (1, 1)",
    ]

    /// Another client empties or rewrites a table once the backup has
    /// started, which is not undone for an older snapshot. PostgreSQL would
    /// read an empty table, so there the backup keeps the other client
    /// waiting. MySQL, MariaDB and SQL Server refuse the read, and the backup
    /// fails.
    static func emptyATable(
        _ driver: DriverID, _ server: TestServer, patience: String, change: String, extra: [String] = []
    ) async throws {
        try await BackupRoundTrip.run(driver, server, setup: extra + shop, copy: { source, empty in
            let own = try await BackupConnection.open(for: source)
            let manager = ConnectionManager()
            let other = try await manager.open(source.config)
            _ = try await BackupRoundTrip.rows(patience, on: other)
            let isEmptied: Bool
            do {
                _ = try await BackupRoundTrip.rows(change, on: other)
                isEmptied = true
            } catch { isEmptied = false }
            await manager.close(other.id)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-moment-\(UUID().uuidString).sql")
            defer { try? FileManager.default.removeItem(at: file) }
            #expect(isEmptied == (driver != .postgres))
            do {
                try await BackupService.backupSQL(session: own.session, to: file, reading: own.reading)
                if isEmptied { Issue.record("The backup goes on without the rows") }
            } catch DriverError.queryFailed(_, let code, _) where isEmptied {
                #expect([1412, 3961].contains(code))
            }
            await BackupConnection.end(own.session).value
            if isEmptied { return "" }
            #expect(try await SQLScriptRunner.run(file, on: empty, options: .restore(on: empty)).isComplete)
            #expect(try await BackupRoundTrip.rows("SELECT order_id FROM a_lines", on: empty) == [[.int(1)]])
            return ""
        }) { _ in }
    }

    static func check(
        _ driver: DriverID, _ server: TestServer, extra: [String] = [], expected: BackupReading = BackupReading()
    ) async throws {
        try await BackupRoundTrip.run(driver, server, setup: extra + shop, copy: { source, empty in
            let begin = try #require(source.dialect.transactions.begin)
            _ = try await BackupRoundTrip.rows(begin, on: source)
            _ = try await BackupRoundTrip.rows("INSERT INTO orders VALUES (9, 'unsaved')", on: source)

            let own = try await BackupConnection.open(for: source)
            #expect(own.reading == expected)
            let manager = ConnectionManager()
            let other = try await manager.open(source.config)
            for sql in ["INSERT INTO orders VALUES (2, 'second')", "INSERT INTO a_lines VALUES (2, 2)"] {
                _ = try await BackupRoundTrip.rows(sql, on: other)
            }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-moment-\(UUID().uuidString).sql")
            defer { try? FileManager.default.removeItem(at: file) }
            try await BackupService.backupSQL(session: own.session, to: file, reading: own.reading)
            await BackupConnection.end(own.session).value

            #expect(await source.hasOpenTransaction())
            let rollback = try #require(source.dialect.transactions.rollback)
            _ = try await BackupRoundTrip.rows(rollback, on: source)
            #expect(try await BackupRoundTrip.rows("SELECT code FROM orders ORDER BY id", on: other) == [[.text("first")], [.text("second")]])
            await manager.close(other.id)

            let report = try await SQLScriptRunner.run(file, on: empty, options: .restore(on: empty))
            #expect(report.isComplete, "\(report)")
            return try String(contentsOf: file, encoding: .utf8)
        }) { trip in
            #expect(trip.text.contains("consistency=snapshot"))
            for table in expected.withoutTransactions { #expect(trip.text.contains("-- Not from the same moment: table \(table) ")) }
            let orders = try await trip.target("SELECT code FROM orders"), lines = try await trip.target("SELECT order_id FROM a_lines")
            #expect(orders == [[.text("first")]])
            #expect(lines == [[.int(1)]])
        }
    }
}
