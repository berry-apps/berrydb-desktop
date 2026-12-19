import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// The six app paths that open a transaction with a plain `BEGIN`, run on a
/// real SQL Server from `BERRYDB_TEST_SQLSERVER`: grid edits
/// (`ChangeSet.apply`), table alterations (`TableAlteration.apply`), table
/// creation (`TableDesign.apply`), login creation (`UserDesign.apply`), CSV
/// import (`CSVImporter.import`) and the editor's manual transaction
/// (`TransactionController`).
///
/// T-SQL opens a transaction with `BEGIN { TRAN | TRANSACTION }`
/// (https://learn.microsoft.com/en-us/sql/t-sql/language-elements/begin-transaction-transact-sql);
/// a plain `BEGIN` starts a `BEGIN…END` block. The symptom this leads to
/// expect on each path: opening the transaction fails, or no transaction is
/// open after it (`@@TRANCOUNT` is not 1), or rows written before a
/// failing step stay after the failure. Each path's checks run in a
/// known-issue block; a path that opens and rolls back its transaction
/// correctly fails with "known issue was not recorded". Connecting and
/// creating tables stay outside the block, so a connection error still
/// fails the test.
///
/// `.serialized`: FreeTDS DB-Library's error and message handlers are
/// process-global C function pointers.
@Suite("SQL Server bare BEGIN reproduction", .serialized, .enabled(if: TestServer.sqlServer != nil))
struct SQLServerBareBeginReproductionTests {
    /// `session` runs the path under test; `observer` is a second connection
    /// that sees only committed rows.
    private struct Fixture: Sendable {
        let manager: ConnectionManager
        let session: Session
        let observer: Session
        let table: String

        func close() async {
            _ = try? await SQLServerBareBegin.rows("IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION", on: session)
            _ = try? await SQLServerBareBegin.rows("DROP TABLE IF EXISTS \(table)", on: observer)
            await manager.close(session.id)
            await manager.close(observer.id)
        }
    }

    private func fixture() async throws -> Fixture {
        DriverRegistry.register(SQLServerDriver.self)
        let server = try #require(TestServer.sqlServer)
        let config = ConnectionConfig(
            driver: .sqlserver, name: "repro", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        )
        let manager = ConnectionManager()
        let session = try await manager.open(config)
        let observer = try await manager.open(config)
        let table = "berry_bare_begin_\(String(UUID().uuidString.prefix(8)).lowercased())"
        let fixture = Fixture(manager: manager, session: session, observer: observer, table: table)
        do {
            _ = try await SQLServerBareBegin.rows("CREATE TABLE \(table) (id INT PRIMARY KEY, name NVARCHAR(50))", on: observer)
        } catch {
            await fixture.close()
            throw error
        }
        return fixture
    }

    private func committedRows(_ fixture: Fixture, id: Int) async throws -> Int {
        try await SQLServerBareBegin.count("SELECT COUNT(*) FROM \(fixture.table) WHERE id = \(id)", on: fixture.observer)
    }

    @Test func changeSetApplyOpensATransaction() async throws {
        let fixture = try await fixture()
        let table = TableRef(name: fixture.table)
        var thrown: (any Error)?
        do {
            try await withKnownIssue("ChangeSet.apply opens its transaction with a plain BEGIN") {
                var single = ChangeSet(table: table, pkColumns: ["id"])
                single.stageInsert(values: ["id": .int(1), "name": .text("one")])
                do {
                    try await single.apply(on: fixture.session)
                    print("SQLServerBareBeginReproductionTests ChangeSet one insert: applied")
                } catch {
                    print("SQLServerBareBeginReproductionTests ChangeSet one insert: \(error)")
                    Issue.record("symptom: applying one insert failed: \(error)")
                }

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
                let left = try await committedRows(fixture, id: 2)
                print("SQLServerBareBeginReproductionTests ChangeSet failing step: error \(failingError.map { "\($0)" } ?? "none"), rows left \(left)")
                if left != 0 {
                    Issue.record("symptom: \(left) row written before the failing step stayed")
                }
            } matching: { SQLServerBareBegin.isSymptom($0) }
        } catch {
            thrown = error
        }
        await fixture.close()
        if let thrown { throw thrown }
    }

    @Test func tableAlterationApplyOpensATransaction() async throws {
        let fixture = try await fixture()
        let original = TableDesign(name: fixture.table, columns: [
            ColumnDesign(name: "id", type: "INT", isNullable: false, isPrimaryKey: true),
            ColumnDesign(name: "name", type: "NVARCHAR(50)"),
        ])
        var thrown: (any Error)?
        do {
            try await withKnownIssue("TableAlteration.apply opens its transaction with a plain BEGIN") {
                var added = original
                added.columns.append(ColumnDesign(name: "added", type: "INT"))
                do {
                    try await TableAlteration(original: original, edited: added, driver: .sqlserver).apply(on: fixture.session)
                    print("SQLServerBareBeginReproductionTests TableAlteration one column: applied")
                } catch {
                    print("SQLServerBareBeginReproductionTests TableAlteration one column: \(error)")
                    Issue.record("symptom: adding one column failed: \(error)")
                }

                // The second column's type does not exist, so the alteration
                // fails after its first statement ran.
                let current = try await columnNames(fixture)
                var failing = TableDesign(name: fixture.table, columns: current.map { ColumnDesign(name: $0, type: "INT") })
                let before = failing
                failing.columns.append(ColumnDesign(name: "kept", type: "INT"))
                failing.columns.append(ColumnDesign(name: "broken", type: "berry_no_such_type"))
                var failingError: (any Error)?
                do {
                    try await TableAlteration(original: before, edited: failing, driver: .sqlserver).apply(on: fixture.session)
                } catch {
                    failingError = error
                }
                let after = try await columnNames(fixture)
                print("SQLServerBareBeginReproductionTests TableAlteration failing step: error \(failingError.map { "\($0)" } ?? "none"), columns \(after)")
                if after.contains("kept") {
                    Issue.record("symptom: the column added before the failing step stayed")
                }
            } matching: { SQLServerBareBegin.isSymptom($0) }
        } catch {
            thrown = error
        }
        await fixture.close()
        if let thrown { throw thrown }
    }

    @Test func tableDesignApplyOpensATransaction() async throws {
        let fixture = try await fixture()
        let created = fixture.table + "_created"
        let failing = fixture.table + "_failing"
        var thrown: (any Error)?
        do {
            try await withKnownIssue("TableDesign.apply opens its transaction with a plain BEGIN") {
                do {
                    try await TableDesign(name: created, columns: [
                        ColumnDesign(name: "id", type: "INT", isNullable: false, isPrimaryKey: true),
                    ]).apply(on: fixture.session)
                    print("SQLServerBareBeginReproductionTests TableDesign one table: applied")
                } catch {
                    print("SQLServerBareBeginReproductionTests TableDesign one table: \(error)")
                    Issue.record("symptom: creating one table failed: \(error)")
                }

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
                let left = try await SQLServerBareBegin.count(
                    "SELECT COUNT(*) FROM sys.tables WHERE name = '\(failing)'", on: fixture.observer
                )
                print("SQLServerBareBeginReproductionTests TableDesign failing step: error \(failingError.map { "\($0)" } ?? "none"), tables left \(left)")
                if left != 0 {
                    Issue.record("symptom: the table created before the failing step stayed")
                }
            } matching: { SQLServerBareBegin.isSymptom($0) }
        } catch {
            thrown = error
        }
        for table in [created, failing] {
            _ = try? await SQLServerBareBegin.rows("DROP TABLE IF EXISTS \(table)", on: fixture.observer)
        }
        await fixture.close()
        if let thrown { throw thrown }
    }

    /// Creates two server logins with unique names and drops them after;
    /// the login of `BERRYDB_TEST_SQLSERVER` needs ALTER ANY LOGIN.
    @Test func userDesignApplyOpensATransaction() async throws {
        let fixture = try await fixture()
        let suffix = String(UUID().uuidString.prefix(8)).lowercased()
        let created = "berry_login_\(suffix)"
        let failing = "berry_login_failing_\(suffix)"
        // Upper and lower case letters, digits and a symbol, which the
        // server's password policy accepts.
        let password = "Berry-\(UUID().uuidString)"
        var thrown: (any Error)?
        do {
            try await withKnownIssue("UserDesign.apply opens its transaction with a plain BEGIN") {
                do {
                    try await UserDesign(username: created, password: password).apply(on: fixture.session)
                    print("SQLServerBareBeginReproductionTests UserDesign one login: applied")
                } catch {
                    print("SQLServerBareBeginReproductionTests UserDesign one login: \(error)")
                    Issue.record("symptom: creating one login failed: \(error)")
                }

                // The server role does not exist, so the design fails after
                // its CREATE LOGIN ran.
                var failingError: (any Error)?
                do {
                    try await UserDesign(
                        username: failing, password: password,
                        grants: [UserGrantDesign(privilege: "berry_no_such_role", database: "master")]
                    ).apply(on: fixture.session)
                } catch {
                    failingError = error
                }
                let left = try await SQLServerBareBegin.count(
                    "SELECT COUNT(*) FROM sys.server_principals WHERE name = '\(failing)'", on: fixture.observer
                )
                print("SQLServerBareBeginReproductionTests UserDesign failing step: error \(failingError.map { "\($0)" } ?? "none"), logins left \(left)")
                if left != 0 {
                    Issue.record("symptom: the login created before the failing step stayed")
                }
            } matching: { SQLServerBareBegin.isSymptom($0) }
        } catch {
            thrown = error
        }
        for login in [created, failing] {
            _ = try? await SQLServerBareBegin.rows("IF SUSER_ID('\(login)') IS NOT NULL DROP LOGIN [\(login)]", on: fixture.observer)
        }
        await fixture.close()
        if let thrown { throw thrown }
    }

    @Test func csvImportOpensATransaction() async throws {
        let fixture = try await fixture()
        let table = TableRef(name: fixture.table)
        let mapping = [
            CSVImporter.ColumnMapping(csvIndex: 0, tableColumn: "id"),
            CSVImporter.ColumnMapping(csvIndex: 1, tableColumn: "name"),
        ]
        var thrown: (any Error)?
        do {
            try await withKnownIssue("CSVImporter opens its transaction with a plain BEGIN") {
                do {
                    let result = try await CSVImporter.import(
                        records: [CSVParser.Record(line: 2, fields: ["3", "three"])],
                        into: table, mapping: mapping, on: fixture.session
                    )
                    print("SQLServerBareBeginReproductionTests CSV one record: \(result)")
                    if let failure = result.failure {
                        Issue.record("symptom: importing one record failed: \(failure.message)")
                    }
                } catch {
                    print("SQLServerBareBeginReproductionTests CSV one record: \(error)")
                    Issue.record("symptom: importing one record failed: \(error)")
                }

                // One record per batch, and the second repeats the primary key,
                // so the import fails after its first batch ran.
                var failingOutcome = "none"
                do {
                    let result = try await CSVImporter.import(
                        records: [
                            CSVParser.Record(line: 2, fields: ["4", "four"]),
                            CSVParser.Record(line: 3, fields: ["4", "again"]),
                        ],
                        into: table, mapping: mapping, batchSize: 1, on: fixture.session
                    )
                    failingOutcome = "\(result)"
                } catch {
                    failingOutcome = "\(error)"
                }
                let left = try await committedRows(fixture, id: 4)
                print("SQLServerBareBeginReproductionTests CSV failing batch: \(failingOutcome), rows left \(left)")
                if left != 0 {
                    Issue.record("symptom: \(left) row of the batch before the failing one stayed")
                }
            } matching: { SQLServerBareBegin.isSymptom($0) }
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
            try await withKnownIssue("TransactionController opens its transaction with a plain BEGIN") {
                let opened = await controller.begin(session: fixture.session)
                let count = try await SQLServerBareBegin.count("SELECT @@TRANCOUNT", on: fixture.session)
                print("SQLServerBareBeginReproductionTests TransactionController: begin returned \(opened), error \(controller.lastError ?? "none"), @@TRANCOUNT \(count)")
                if !opened {
                    Issue.record("symptom: begin failed: \(controller.lastError ?? "no message")")
                }
                if count != 1 {
                    Issue.record("symptom: @@TRANCOUNT is \(count) after begin")
                }
            } matching: { SQLServerBareBegin.isSymptom($0) }
        } catch {
            thrown = error
        }
        await controller.rollback(session: fixture.session)
        await fixture.close()
        if let thrown { throw thrown }
    }

    private func columnNames(_ fixture: Fixture) async throws -> [String] {
        try await SQLServerBareBegin.rows(
            "SELECT name FROM sys.columns WHERE object_id = OBJECT_ID('\(fixture.table)') ORDER BY column_id",
            on: fixture.observer
        ).compactMap { $0.first?.displayString }
    }
}

enum SQLServerBareBegin {
    /// Only an issue whose comment starts with `symptom:` counts as the known
    /// issue; any other failure fails the test.
    static let isSymptom: KnownIssueMatcher = { issue in
        issue.comments.contains { $0.rawValue.hasPrefix("symptom:") }
    }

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
