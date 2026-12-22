import BerryDriverKit
import BerryDriverMySQL
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Implicit commits on every server of `TestServer.mysqlFamily`. MySQL and
/// MariaDB commit the open transaction at a schema change
/// (https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html,
/// https://mariadb.com/kb/en/sql-statements-that-cause-an-implicit-commit/),
/// so what the app reports as saved or undone has to come from the server.
/// Rows are read on a second session, which sees committed rows only.
@Suite("MySQL transaction scope", .serialized, .enabled(if: !TestServer.mysqlFamily.isEmpty))
struct MySQLTransactionScopeTests {
    private struct Fixture: Sendable {
        let session: Session
        let observer: Session
        let table: String

        func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
            var rows: [[BerryValue]] = []
            for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
                if case .rows(let batch) = event { rows += batch }
            }
            return rows
        }

        func savedIDs() async throws -> [[BerryValue]] {
            try await rows("SELECT id FROM `\(table)` ORDER BY id", on: observer)
        }
    }

    /// Runs `body` with a table `(id INT PRIMARY KEY)` of its own.
    private func withTable(on server: TestServer, _ body: (Fixture) async throws -> Void) async throws {
        DriverRegistry.register(MySQLDriver.self)
        let config = ConnectionConfig(
            driver: .mysql, name: server.label, host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
        let manager = ConnectionManager()
        let session = try await manager.open(config)
        let observer: Session
        do {
            observer = try await manager.open(config)
        } catch {
            await manager.close(session.id)
            throw error
        }
        let table = "berry_tx_\(UUID().uuidString.prefix(8).lowercased())"
        let fixture = Fixture(session: session, observer: observer, table: table)
        // Held until the tables are dropped.
        var failure: (any Error)?
        do {
            _ = try await fixture.rows("CREATE TABLE `\(table)` (id INT PRIMARY KEY) ENGINE = InnoDB", on: session)
            try await body(fixture)
        } catch {
            failure = error
        }
        _ = try? await fixture.rows("ROLLBACK", on: session)
        _ = try? await fixture.rows("DROP TABLE IF EXISTS `\(table)`, `\(table)_two`", on: session)
        await manager.close(observer.id)
        await manager.close(session.id)
        if let failure { throw failure }
    }

    /// The second column's type does not exist. Both columns are clauses of
    /// one ALTER TABLE, so the first is not added either. The server commits
    /// each statement by itself, so as two statements the first would stay.
    @Test(arguments: TestServer.mysqlFamily)
    func alterFailureLeavesNothingApplied(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let ref = TableRef(name: fixture.table)
            let introspector = fixture.observer.connection.introspector
            let original = TableDesign(detail: try await introspector.tableDetail(ref))
            var edited = original
            edited.columns.append(ColumnDesign(name: "added", type: "INT"))
            edited.columns.append(ColumnDesign(name: "broken", type: "berry_no_such_type"))

            await #expect(throws: DriverError.self) {
                try await TableAlteration(original: original, edited: edited, driver: .mysql).apply(on: fixture.session)
            }

            #expect(try await introspector.tableDetail(ref).columns.map(\.name) == ["id"])
        }
    }

    /// The index names a column the new table does not have. The table is
    /// committed by then, and the error has to say so.
    @Test(arguments: TestServer.mysqlFamily)
    func createFailureReportsTheTableThatStays(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let created = fixture.table + "_two"
            let design = TableDesign(
                name: created, columns: [ColumnDesign(name: "id", type: "INT", isNullable: false, isPrimaryKey: true)],
                indexes: [IndexDesign(name: "idx_missing", columns: ["missing"])]
            )

            let error = try await #require(throws: PartialApplyError.self) {
                try await design.apply(on: fixture.session)
            }

            #expect(error.applied.count == 1)
            #expect(error.applied.first?.contains(created) == true)
            #expect(error.total == 2)
            let detail = try await fixture.observer.connection.introspector.tableDetail(TableRef(name: created))
            #expect(detail.columns.map(\.name) == ["id"])
        }
    }

    /// A script of row changes only is undone as a whole.
    @Test(arguments: TestServer.mysqlFamily)
    func continueOnErrorRollsBackAScriptWithoutDDL(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let options = TransactionScope.Options(continueOnError: true, recordHistory: false)
            let outcome = try await TransactionScope.run(on: fixture.session, options: options) { runner in
                for (offset, id) in [1, 1, 2].enumerated() {
                    try await runner.run("INSERT INTO `\(fixture.table)` VALUES (\(id))", line: offset + 1)
                }
                return (0, .rollback)
            }

            #expect(outcome.failures.map(\.line) == [2])
            #expect(outcome.isAtomic)
            #expect(outcome.kept == 0)
            #expect(try await fixture.savedIDs() == [])
        }
    }

    /// The CREATE saves the row before it, so a rollback undoes neither.
    @Test(arguments: TestServer.mysqlFamily, [true, false])
    func aSchemaChangeInAScriptIsReportedAsSaved(server: TestServer, continueOnError: Bool) async throws {
        try await withTable(on: server) { fixture in
            let table = fixture.table
            let options = TransactionScope.Options(continueOnError: continueOnError, recordHistory: false)
            let outcome = try await TransactionScope.run(on: fixture.session, options: options) { runner in
                for sql in [
                    "INSERT INTO `\(table)` VALUES (1)", "CREATE TABLE `\(table)_two` (id INT)",
                    "INSERT INTO `\(table)` VALUES (2)",
                ] {
                    try await runner.run(sql)
                }
                return (0, .rollback)
            }

            #expect(!outcome.isAtomic)
            #expect(outcome.kept == 3)
            #expect(try await fixture.savedIDs() == [[.int(1)], [.int(2)]])
        }
    }

    /// With autocommit off the server opens a transaction of its own after
    /// the CREATE, and the row in it is saved only by the COMMIT the scope
    /// still sends. With autocommit on that COMMIT finds nothing open and is
    /// accepted.
    @Test(arguments: TestServer.mysqlFamily, [true, false])
    func aCommitAfterASchemaChangeSavesTheRest(server: TestServer, autocommit: Bool) async throws {
        try await withTable(on: server) { fixture in
            let table = fixture.table
            _ = try await fixture.rows("SET autocommit = \(autocommit ? 1 : 0)", on: fixture.session)
            let options = TransactionScope.Options(recordHistory: false)
            let outcome = try await TransactionScope.run(on: fixture.session, options: options) { runner in
                for sql in [
                    "INSERT INTO `\(table)` VALUES (1)", "CREATE TABLE `\(table)_two` (id INT)",
                    "INSERT INTO `\(table)` VALUES (2)",
                ] {
                    try await runner.run(sql)
                }
                return (0, .commit)
            }

            #expect(!outcome.isAtomic)
            #expect(outcome.kept == 3)
            #expect(try await fixture.savedIDs() == [[.int(1)], [.int(2)]])
        }
    }

    /// Servers differ in which refused schema changes commit first, so the
    /// report is compared with the rows another session sees.
    @Test(arguments: TestServer.mysqlFamily)
    func aRefusedSchemaChangeIsReportedAsTheServerLeftIt(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let table = fixture.table
            for (offset, sql) in ["DROP TABLE `\(table)_missing`", "CREATE TABLE `\(table)` (id INT)", "CREATE TABLE"].enumerated() {
                let outcome = try await TransactionScope.run(on: fixture.session) { runner -> (Bool, TransactionScope.End) in
                    try await runner.run("INSERT INTO `\(table)` VALUES (\(offset))")
                    do {
                        try await runner.run(sql)
                    } catch {
                        return (true, .rollback)
                    }
                    return (false, .rollback)
                }

                #expect(outcome.value, "\(server.label) accepted \(sql)")
                let saved = try await fixture.savedIDs().contains([.int(Int64(offset))])
                #expect(saved == !outcome.isAtomic, "\(server.label): \(sql)")
                #expect(outcome.kept == (saved ? 1 : 0), "\(server.label): \(sql)")
            }
        }
    }

    /// `mayCommitImplicitly` decides which statements get a savepoint to
    /// probe with, so a statement it calls safe must keep the transaction.
    @Test(arguments: TestServer.mysqlFamily)
    func statementsReadAsSafeKeepTheTransaction(server: TestServer) async throws {
        try await withTable(on: server) { fixture in
            let table = fixture.table
            let transactions = fixture.session.dialect.transactions
            _ = try await fixture.rows("START TRANSACTION", on: fixture.session)
            for sql in [
                "INSERT INTO `\(table)` VALUES (1)", "REPLACE INTO `\(table)` VALUES (1)", "UPDATE `\(table)` SET id = 2",
                "DELETE FROM `\(table)`", "SELECT 1", "WITH c AS (SELECT 1) SELECT * FROM c", "SHOW TABLES",
                "EXPLAIN SELECT 1", "DESCRIBE `\(table)`", "DO 1", "SET NAMES utf8mb4", "SET @berry = 1",
                "CREATE TEMPORARY TABLE `\(table)_temp` (id INT)", "DROP TEMPORARY TABLE `\(table)_temp`",
                "/*!40101 SET @berry = 2 */",
            ] {
                #expect(!transactions.mayCommitImplicitly(sql))
                _ = try await fixture.rows("SAVEPOINT berry_probe", on: fixture.session)
                _ = try await fixture.rows(sql, on: fixture.session)
                do {
                    _ = try await fixture.rows("RELEASE SAVEPOINT berry_probe", on: fixture.session)
                } catch {
                    Issue.record("\(server.label): \(sql) ended the transaction: \(error)")
                    _ = try await fixture.rows("START TRANSACTION", on: fixture.session)
                }
            }
            _ = try await fixture.rows("ROLLBACK", on: fixture.session)
        }
    }
}
