import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// The six app paths that wrap their statements in a transaction, run on a
/// real SQL Server from `BERRYDB_TEST_SQLSERVER`: grid edits
/// (`ChangeSet.apply`), table alterations (`TableAlteration.apply`), table
/// creation (`TableDesign.apply`), login creation (`UserDesign.apply`), CSV
/// import (`CSVImporter.import`) and the editor's manual transaction
/// (`TransactionController`).
///
/// T-SQL opens a transaction with `BEGIN { TRAN | TRANSACTION }`
/// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/begin-transaction-transact-sql);
/// a plain `BEGIN` starts a `BEGIN...END` block and fails with "Incorrect
/// syntax near 'BEGIN'". These paths sent a plain `BEGIN` before they took
/// the statement from `SQLDialect.transactions`. Each test checks
/// that one run of its path commits, that a run whose later step fails
/// leaves nothing it wrote before that step, and that no transaction stays
/// open on the session afterwards.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server app transactions", .serialized, .enabled(if: TestServer.sqlServer != nil))
struct SQLServerAppTransactionTests {
    /// `session` runs the path under test; `observer` is a second connection
    /// that sees only committed rows.
    private struct Fixture: Sendable {
        let manager: ConnectionManager
        let session: Session
        let observer: Session
        let table: String

        func close() async {
            _ = try? await SQLServerAppTransaction.rows("IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION", on: session)
            _ = try? await SQLServerAppTransaction.rows("DROP TABLE IF EXISTS \(table)", on: observer)
            await manager.close(session.id)
            await manager.close(observer.id)
        }
    }

    private func fixture() async throws -> Fixture {
        DriverRegistry.register(SQLServerDriver.self)
        let server = try #require(TestServer.sqlServer)
        let config = ConnectionConfig(
            driver: .sqlserver, name: "app-transactions", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
        let manager = ConnectionManager()
        let session = try await manager.open(config)
        let observer = try await manager.open(config)
        let table = "berry_app_tx_\(String(UUID().uuidString.prefix(8)).lowercased())"
        let fixture = Fixture(manager: manager, session: session, observer: observer, table: table)
        do {
            _ = try await SQLServerAppTransaction.rows("CREATE TABLE \(table) (id INT PRIMARY KEY, name NVARCHAR(50))", on: observer)
        } catch {
            await fixture.close()
            throw error
        }
        return fixture
    }

    private func committedRows(_ fixture: Fixture, id: Int) async throws -> Int {
        try await SQLServerAppTransaction.count("SELECT COUNT(*) FROM \(fixture.table) WHERE id = \(id)", on: fixture.observer)
    }

    /// A path that fails part way rolls back; a transaction left open would
    /// hold its locks and swallow the user's next statements. Checked before
    /// the observer reads, since that read would wait on those locks instead
    /// of failing; a failed check ends the test, and `Fixture.close` rolls
    /// the transaction back.
    private func requireNoOpenTransaction(_ fixture: Fixture) async throws {
        let count = try await SQLServerAppTransaction.count("SELECT @@TRANCOUNT", on: fixture.session)
        try #require(count == 0)
    }

    @Test func changeSetApplyRollsBackAFailedStep() async throws {
        let fixture = try await fixture()
        let table = TableRef(name: fixture.table)
        var thrown: (any Error)?
        do {
            var single = ChangeSet(table: table, pkColumns: ["id"])
            single.stageInsert(values: ["id": .int(1), "name": .text("one")])
            try await single.apply(on: fixture.session)
            #expect(try await committedRows(fixture, id: 1) == 1)

            // The second insert repeats the primary key, so the change set
            // fails after its first statement ran.
            var failing = ChangeSet(table: table, pkColumns: ["id"])
            failing.stageInsert(values: ["id": .int(2), "name": .text("two")])
            failing.stageInsert(values: ["id": .int(2), "name": .text("again")])
            var failingError: (any Error)?
            do {
                try await failing.apply(on: fixture.session)
            } catch {
                failingError = error
            }
            #expect(failingError != nil)
            try await requireNoOpenTransaction(fixture)
            #expect(try await committedRows(fixture, id: 2) == 0)
        } catch {
            thrown = error
        }
        await fixture.close()
        if let thrown { throw thrown }
    }

    @Test func tableAlterationApplyRollsBackAFailedStep() async throws {
        let fixture = try await fixture()
        let introspector = fixture.observer.connection.introspector
        let table = TableRef(name: fixture.table)
        var thrown: (any Error)?
        do {
            let original = TableDesign(detail: try await introspector.tableDetail(table))
            var added = original
            added.columns.append(ColumnDesign(name: "added", type: "INT"))
            try await TableAlteration(original: original, edited: added, driver: .sqlserver).apply(on: fixture.session)
            #expect(try await columnNames(fixture).contains("added"))

            // The second column's type does not exist, so the alteration
            // fails after its first statement ran.
            let before = TableDesign(detail: try await introspector.tableDetail(table))
            var failing = before
            failing.columns.append(ColumnDesign(name: "kept", type: "INT"))
            failing.columns.append(ColumnDesign(name: "broken", type: "berry_no_such_type"))
            var failingError: (any Error)?
            do {
                try await TableAlteration(original: before, edited: failing, driver: .sqlserver).apply(on: fixture.session)
            } catch {
                failingError = error
            }
            #expect(failingError != nil)
            try await requireNoOpenTransaction(fixture)
            let after = try await columnNames(fixture)
            #expect(!after.contains("kept"))
        } catch {
            thrown = error
        }
        await fixture.close()
        if let thrown { throw thrown }
    }

    @Test func tableDesignApplyRollsBackAFailedStep() async throws {
        let fixture = try await fixture()
        let created = fixture.table + "_created"
        let failing = fixture.table + "_failing"
        var thrown: (any Error)?
        do {
            try await TableDesign(name: created, columns: [
                ColumnDesign(name: "id", type: "INT", isNullable: false, isPrimaryKey: true),
            ]).apply(on: fixture.session)
            #expect(try await tableCount(named: created, fixture) == 1)

            // The index names a column the table does not have, so the
            // design fails after its CREATE TABLE ran.
            var failingError: (any Error)?
            do {
                try await TableDesign(
                    name: failing,
                    columns: [ColumnDesign(name: "id", type: "INT", isNullable: false, isPrimaryKey: true)],
                    indexes: [IndexDesign(name: failing + "_index", columns: ["berry_no_such_column"])]
                ).apply(on: fixture.session)
            } catch {
                failingError = error
            }
            #expect(failingError != nil)
            try await requireNoOpenTransaction(fixture)
            #expect(try await tableCount(named: failing, fixture) == 0)
        } catch {
            thrown = error
        }
        for table in [created, failing] {
            _ = try? await SQLServerAppTransaction.rows("DROP TABLE IF EXISTS \(table)", on: fixture.observer)
        }
        await fixture.close()
        if let thrown { throw thrown }
    }

    /// Creates two server logins with unique names and drops them after;
    /// the login of `BERRYDB_TEST_SQLSERVER` needs ALTER ANY LOGIN. A login
    /// created inside a transaction that rolls back is removed with it
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-login-transact-sql).
    @Test func userDesignApplyRollsBackAFailedStep() async throws {
        let fixture = try await fixture()
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        let created = "berry_login_\(suffix)"
        let failing = "berry_login_failing_\(suffix)"
        // Upper and lower case letters, digits and a symbol, which the
        // server's password policy accepts.
        let password = "Berry-\(UUID().uuidString)"
        var thrown: (any Error)?
        do {
            try await UserDesign(username: created, password: password).apply(on: fixture.session)
            #expect(try await loginCount(named: created, fixture) == 1)

            // The server role does not exist, so the design fails after its
            // CREATE LOGIN ran. The dialect offers it as a choice, because a
            // design with any other role is refused before a statement runs.
            let server = SQLServerDialect()
            let offering = TestSQLDialect(
                transactions: server.transactions,
                createUser: { server.createUserSQL(username: $0, password: $1, host: $2) },
                grant: { server.grantSQL(privilege: $0, on: $1, to: $2, host: $3) },
                grantOptions: [GrantOption("berry_no_such_role", scope: .serverRole)]
            )
            let session = fixture.session
            let offeringSession = Session(
                id: session.id, profileID: session.profileID, isProduction: session.isProduction, config: session.config,
                connection: session.connection, capabilities: session.capabilities, dialect: offering,
                driverDisplayName: session.driverDisplayName, tunnel: nil, recordHistory: false
            )
            var failingError: (any Error)?
            do {
                try await UserDesign(
                    username: failing, password: password, grants: [UserGrantDesign(privilege: "berry_no_such_role")]
                ).apply(on: offeringSession)
            } catch {
                failingError = error
            }
            #expect(failingError?.localizedDescription.contains("berry_no_such_role") == true, "\(String(describing: failingError))")
            // The designer's own refusal names the role too, and leaves no
            // login either because nothing ran.
            if case .unsupported? = failingError as? DriverError {
                Issue.record("the design was refused before the server saw it")
            }
            try await requireNoOpenTransaction(fixture)
            #expect(try await loginCount(named: failing, fixture) == 0)
        } catch {
            thrown = error
        }
        for login in [created, failing] {
            _ = try? await SQLServerAppTransaction.rows("IF SUSER_ID('\(login)') IS NOT NULL DROP LOGIN [\(login)]", on: fixture.observer)
        }
        await fixture.close()
        if let thrown { throw thrown }
    }

    @Test func csvImportRollsBackAFailedBatch() async throws {
        let fixture = try await fixture()
        let table = TableRef(name: fixture.table)
        let mapping = [
            CSVImporter.ColumnMapping(csvIndex: 0, tableColumn: "id"),
            CSVImporter.ColumnMapping(csvIndex: 1, tableColumn: "name"),
        ]
        var thrown: (any Error)?
        do {
            let single = try await CSVImporter.import(
                records: [CSVParser.Record(line: 2, fields: ["3", "three"])],
                into: table, mapping: mapping, on: fixture.session
            )
            #expect(single.failure == nil)
            #expect(try await committedRows(fixture, id: 3) == 1)

            // One record per batch, and the second repeats the primary key,
            // so the import fails after its first batch ran.
            let failing = try await CSVImporter.import(
                records: [
                    CSVParser.Record(line: 2, fields: ["4", "four"]),
                    CSVParser.Record(line: 3, fields: ["4", "again"]),
                ],
                into: table, mapping: mapping, batchSize: 1, on: fixture.session
            )
            #expect(failing.failure?.line == 3)
            try await requireNoOpenTransaction(fixture)
            #expect(try await committedRows(fixture, id: 4) == 0)
        } catch {
            thrown = error
        }
        await fixture.close()
        if let thrown { throw thrown }
    }

    /// A production import reads one row of the table first, then asks. In an
    /// open transaction its rows wait for the COMMIT, so they are counted on
    /// the session that wrote them: the observer would wait on their locks.
    @Test func productionCSVImportJoinsTheTransaction() async throws {
        let fixture = try await fixture()
        let table = fixture.table
        // SQL Server 2022 refused a row without `name` in the table this
        // connection (FreeTDS 1.6) creates: the column takes no NULL.
        let columns = ["id", "name"]
        var thrown: (any Error)?
        do {
            let empty = try await ProductionCSVImport.prompt(importing: [5], into: table, columns: columns, on: fixture.session)
            #expect(empty.estimate == ProductionCSVImport.estimate(1, into: table, .empty))
            try await requireNoOpenTransaction(fixture)

            _ = try await SQLServerAppTransaction.rows("BEGIN TRANSACTION", on: fixture.session)
            let prompt = try await ProductionCSVImport.prompt(importing: [6, 7], into: table, columns: columns, on: fixture.session)
            #expect(prompt.estimate == ProductionCSVImport.estimate(2, into: table, .holdsRows))
            #expect(prompt.expectedTypedName == fixture.session.config.database)
            #expect(try await SQLServerAppTransaction.count("SELECT @@TRANCOUNT", on: fixture.session) == 1)
            #expect(try await SQLServerAppTransaction.count("SELECT COUNT(*) FROM \(table)", on: fixture.session) == 3)

            _ = try await SQLServerAppTransaction.rows("ROLLBACK TRANSACTION", on: fixture.session)
            #expect(try await committedRows(fixture, id: 5) == 1)
            #expect(try await committedRows(fixture, id: 6) == 0)
        } catch {
            thrown = error
        }
        await fixture.close()
        if let thrown { throw thrown }
    }

    @MainActor
    @Test func transactionControllerOpensATransaction() async throws {
        let fixture = try await fixture()
        let controller = TransactionController()
        controller.autoCommit = false
        var thrown: (any Error)?
        do {
            let opened = await controller.begin(session: fixture.session)
            #expect(opened, "\(controller.lastError ?? "no message")")
            #expect(controller.isActive)
            let count = try await SQLServerAppTransaction.count("SELECT @@TRANCOUNT", on: fixture.session)
            #expect(count == 1)
        } catch {
            thrown = error
        }
        await controller.rollback(session: fixture.session)
        await fixture.close()
        if let thrown { throw thrown }
    }

    private func columnNames(_ fixture: Fixture) async throws -> [String] {
        try await SQLServerAppTransaction.rows(
            "SELECT name FROM sys.columns WHERE object_id = OBJECT_ID('\(fixture.table)') ORDER BY column_id",
            on: fixture.observer
        ).compactMap { $0.first?.displayString }
    }

    private func tableCount(named name: String, _ fixture: Fixture) async throws -> Int {
        try await SQLServerAppTransaction.count("SELECT COUNT(*) FROM sys.tables WHERE name = '\(name)'", on: fixture.observer)
    }

    private func loginCount(named name: String, _ fixture: Fixture) async throws -> Int {
        try await SQLServerAppTransaction.count(
            "SELECT COUNT(*) FROM sys.server_principals WHERE name = '\(name)'", on: fixture.observer
        )
    }
}

enum SQLServerAppTransaction {
    static func rows(_ sql: String, on session: Session) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in QueryService.execute(sql, on: session, autoLimit: nil, recordHistory: false) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }

    static func count(_ sql: String, on session: Session) async throws -> Int {
        let result = try await rows(sql, on: session)
        guard case .int(let value) = result.first?.first else {
            throw ConformanceFailure("\(sql) returned \(result)")
        }
        return Int(value)
    }
}
