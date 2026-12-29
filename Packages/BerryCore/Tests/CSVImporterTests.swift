import BerryDriverDynamoDB
import BerryDriverKit
import BerryDriverPostgres
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// What a CSV import asks before it runs and what it leaves in history. The
/// rows of a file are the user's data, so none may reach the history, which
/// the assistant can read.
@Suite("CSV import approval and history")
struct CSVImporterTests {
    private static let refused = DriverError.queryFailed(message: "refused", code: nil)
    private static let file = CSVImporter.SourceFile(name: "people.csv", byteCount: 2_048)
    private static let read = #"SELECT * FROM "people" LIMIT 1"#

    /// The table answers the read of its first row with one row.
    private static let tableHoldsRows = RecordedConnection.Reply.rows("SELECT *", columns: ["id"], rows: [[.int(9)]])

    /// A session that records history under a profile of its own, on a
    /// connection that completes every statement it has no reply for.
    private func session(
        on connection: any DriverConnection, isProduction: Bool = true, driver: DriverID = .sqlite,
        dialect: any SQLDialect = TestSQLDialect()
    ) -> Session {
        Session(
            id: UUID(), profileID: UUID(), isProduction: isProduction,
            config: ConnectionConfig(driver: driver, name: "Shop", database: "shop"),
            connection: connection, capabilities: Capabilities(transactions: true), dialect: dialect,
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: true
        )
    }

    /// Five rows in batches of two; the file's header is line 1.
    @discardableResult
    private func importFiveRows(
        on session: Session, presenter: (any WritePrompter)?
    ) async throws -> CSVImporter.Result {
        try await CSVImporter.import(
            records: (1...5).map { CSVParser.Record(line: $0 + 1, fields: ["\($0)"]) },
            into: TableRef(name: "people"), mapping: [.init(csvIndex: 0, tableColumn: "id")], batchSize: 2,
            from: Self.file, on: session, presenter: presenter
        )
    }

    private func inserts(_ connection: RecordedConnection) -> [String] {
        connection.statements.filter { $0.hasPrefix("INSERT") }
    }

    private func rowImport(_ contents: RowImportEstimate.TableContents) -> WriteEstimate {
        .rowImport(RowImportEstimate(table: "people", rowCount: 5, tableContents: contents))
    }

    // MARK: One question

    /// The connection is replaced while the question is open, and another
    /// window is told what was lost with it. Neither the rows are sent nor
    /// what empties the table before them.
    @Test(arguments: [CSVImporter.Mode.add, .replace])
    func anImportConfirmedForALostConnectionDoesNotRun(mode: CSVImporter.Mode) async throws {
        struct ApprovesAfterwards: WritePrompter {
            let meanwhile: @Sendable () async -> Void

            func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
                await meanwhile()
                return .approved(typed: prompt.expectedTypedName)
            }
        }
        let connection = RecordedConnection(
            matching: .contains, replies: [Self.tableHoldsRows, .rows("COUNT(*)", columns: ["count"], rows: [[.int(0)]])]
        )
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let prompter = ApprovesAfterwards {
            _ = session.suspend()
            session.gate.resume(refusingNext: [.transactionLost])
            let told = await #expect(throws: DriverError.self) {
                for try await _ in QueryService.execute("SELECT 1", on: session) {}
            }
            #expect(told?.localizedDescription == DriverError.notSent(.transactionLost).localizedDescription)
        }

        let error = await #expect(throws: DriverError.self) {
            _ = try await CSVImporter.import(
                records: [CSVParser.Record(line: 2, fields: ["1"])], into: TableRef(name: "people"),
                mapping: [.init(csvIndex: 0, tableColumn: "id")], mode: mode, from: Self.file, on: session, presenter: prompter
            )
        }

        #expect(error?.localizedDescription == DriverError.notSent(.connectionDown).localizedDescription)
        #expect(inserts(connection).isEmpty)
        #expect(!connection.statements.contains { $0.hasPrefix("DELETE") })
    }

    @Test func productionImportPromptsOnce() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [Self.tableHoldsRows])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let prompter = RecordingPrompter(.typeExpectedName)

        let result = try await importFiveRows(on: session, presenter: prompter)

        #expect(result == CSVImporter.Result(insertedRows: 5, failure: nil))
        #expect(prompter.prompts.count == 1)
        let prompt = try #require(prompter.prompts.first)
        #expect(prompt.level == .typedConfirm(objectName: "shop", reason: .importOnProduction(table: "people")))
        #expect(prompt.scriptName == "people.csv")
        #expect(prompt.byteCount == 2_048)
        #expect(prompt.estimate == rowImport(.holdsRows))
        #expect(prompt.operations.isEmpty)
        // The answer comes before the transaction, which would otherwise
        // hold its locks for as long as the dialog is open.
        #expect(connection.statements.prefix(2) == [Self.read, "BEGIN IMMEDIATE"])
        #expect(inserts(connection).count == 3)
        #expect(connection.statements.last == "COMMIT")
    }

    @Test func importIntoAnEmptyTableNeedsNoTypedName() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let prompter = RecordingPrompter(.type(nil))

        let result = try await importFiveRows(on: session, presenter: prompter)

        #expect(result.insertedRows == 5)
        #expect(prompter.prompts.map(\.level) == [.confirm(.importOnProduction(table: "people"))])
        #expect(prompter.prompts.first?.estimate == rowImport(.empty))
        #expect(inserts(connection).count == 3)
    }

    /// An account that may insert and not read says nothing about the
    /// table, so it is asked about as one that holds rows.
    @Test func importIntoAnUnreadableTableNeedsTheTypedName() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.fails("SELECT *")])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let prompter = RecordingPrompter(.typeExpectedName)

        let result = try await importFiveRows(on: session, presenter: prompter)

        #expect(result.insertedRows == 5)
        #expect(prompter.prompts.map(\.level) == [
            .typedConfirm(objectName: "shop", reason: .importOnProduction(table: "people")),
        ])
        #expect(prompter.prompts.first?.estimate == rowImport(.unknown))
    }

    /// Nobody can answer for a table when the connection is gone.
    @Test func aConnectionLostWhileReadingTheTableEndsTheImport() async throws {
        let connection = RecordedConnection(
            matching: .contains, replies: [.fails("SELECT *", with: DriverError.connectionLost("closed"))]
        )
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let prompter = RecordingPrompter(.typeExpectedName)

        let error = try await #require(throws: DriverError.self) {
            try await self.importFiveRows(on: session, presenter: prompter)
        }

        guard case .connectionLost = error else {
            Issue.record("expected connectionLost, got \(error)")
            return
        }
        #expect(prompter.prompts.isEmpty)
        #expect(inserts(connection).isEmpty)
    }

    @Test(arguments: [RecordingPrompter.Behaviour.decline, .type("shop2"), .type(nil)])
    func declinedGateInsertsNothing(answer: RecordingPrompter.Behaviour) async throws {
        let connection = RecordedConnection(matching: .contains, replies: [Self.tableHoldsRows])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let error = try await #require(throws: DriverError.self) {
            try await self.importFiveRows(on: session, presenter: RecordingPrompter(answer))
        }

        guard case .cancelled = error else {
            Issue.record("expected cancelled, got \(error)")
            return
        }
        #expect(connection.statements == [Self.read])
    }

    @Test func productionImportWithoutAPrompterInsertsNothing() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        await #expect(throws: DriverError.self) { try await self.importFiveRows(on: session, presenter: nil) }

        #expect(inserts(connection).isEmpty)
    }

    @Test func offProductionNothingIsAskedOrReadAhead() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [Self.tableHoldsRows])
        let session = session(on: connection, isProduction: false)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let prompter = RecordingPrompter(.decline)

        let result = try await importFiveRows(on: session, presenter: prompter)

        #expect(result.insertedRows == 5)
        #expect(prompter.prompts.isEmpty)
        #expect(connection.statements.first == "BEGIN IMMEDIATE")
    }

    // MARK: The approval

    /// The batch holding 4 fails and is replayed in parts, all under the
    /// answer already given.
    @Test func pinpointUsesSameAuthorization() async throws {
        let connection = RecordedConnection(
            matching: .contains, replies: [Self.tableHoldsRows, .fails("('4')", with: Self.refused)]
        )
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let prompter = RecordingPrompter(.typeExpectedName)

        let result = try await importFiveRows(on: session, presenter: prompter)

        #expect(result.failure == CSVImporter.Failure(line: 5, message: Self.refused.localizedDescription))
        #expect(prompter.prompts.count == 1)
        #expect(inserts(connection).map { $0.components(separatedBy: "VALUES").last ?? "" } == [
            "\n  ('1'),\n  ('2')", "\n  ('3'),\n  ('4')", "\n  ('3')", "\n  ('4')",
        ])
    }

    /// Each refused half is undone, so the first refused row of a large
    /// statement takes few tries.
    @Test(arguments: [1, 2, 499, 500, 501, 700, 999, 1_000])
    func theFirstRefusedRowOfALargeStatementIsFoundInHalves(refusedRow: Int) async throws {
        let connection = RecordedConnection(
            matching: .contains,
            replies: [.fails("('\(refusedRow)')", with: Self.refused), .fails("('1000')", with: DriverError.queryFailed(message: "later", code: nil))]
        )
        let session = session(on: connection, isProduction: false)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let result = try await CSVImporter.import(
            records: (1...1_000).map { CSVParser.Record(line: $0 + 1, fields: ["\($0)"]) },
            into: TableRef(name: "people"), mapping: [.init(csvIndex: 0, tableColumn: "id")], batchSize: 1_000, on: session
        )

        #expect(result == .init(insertedRows: 0, failure: .init(line: refusedRow + 1, message: Self.refused.localizedDescription)))
        #expect(inserts(connection).count <= 12)
        #expect(connection.statements.last == "ROLLBACK")
        #expect(!connection.statements.contains("COMMIT"))
    }

    /// The replay would wait for the limit again and blame the first line.
    @Test func aLimitOfTheServerIsNoLinesFault() async throws {
        var fields = ServerErrorFields()
        fields.isStop = true
        let limit = DriverError.queryFailed(message: "statement timeout", code: nil, fields: fields)
        let connection = RecordedConnection(matching: .contains, replies: [Self.tableHoldsRows, .fails("('4')", with: limit)])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let result = try await importFiveRows(on: session, presenter: RecordingPrompter(.typeExpectedName))

        #expect(result.insertedRows == 0)
        #expect(result.failure == CSVImporter.Failure(line: 4, lastLine: 5, message: limit.localizedDescription))
        #expect(inserts(connection).count == 2)
    }

    /// The batch with 4 is refused, and the limit ends its replay at 3.
    @Test func aLimitDuringTheReplayBlamesNoLine() async throws {
        var fields = ServerErrorFields()
        fields.isStop = true
        let limit = DriverError.queryFailed(message: "statement timeout", code: nil, fields: fields)
        let connection = RecordedConnection(
            matching: .contains, replies: [Self.tableHoldsRows, .fails("('4')", with: Self.refused), .fails("('3')", with: limit)]
        )
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let result = try await importFiveRows(on: session, presenter: RecordingPrompter(.typeExpectedName))

        #expect(result.failure == CSVImporter.Failure(line: 4, lastLine: 5, message: Self.refused.localizedDescription))
        #expect(inserts(connection).count == 3)
    }

    /// It ends with the import, whether that succeeds, fails or throws.
    @Test(arguments: [nil, "('4')", "COMMIT"])
    func theApprovalEndsWithTheImport(failing: String?) async throws {
        let connection = RecordedConnection(
            matching: .contains, replies: failing.map { [.fails($0, with: Self.refused)] } ?? []
        )
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let authorization = try #require(await QueryService.authorizeRowImport(
            from: Self.file, rowCount: 1, into: TableRef(name: "people"), on: session,
            presenter: RecordingPrompter(.typeExpectedName)
        ))
        let insert = #"INSERT INTO "people" ("id") VALUES ('9')"#
        func covers() -> Bool {
            authorization.covers(
                insert, operations: DangerGuard.classify(insert, driver: session.config.driver), sessionID: session.id,
                policy: QueryService.policy(for: session)
            )
        }
        #expect(covers())

        _ = try? await CSVImporter.importRows(
            [CSVParser.Record(line: 2, fields: ["4"])], into: TableRef(name: "people"),
            mapping: [.init(csvIndex: 0, tableColumn: "id")], batchSize: 2, on: session,
            authorization: authorization
        )

        #expect(!inserts(connection).isEmpty)
        #expect(!covers())
    }

    // MARK: History

    /// The first import succeeds; the second fails, so its batch is
    /// replayed. Neither leaves a row, nor the read of the table.
    @Test(arguments: [true, false])
    func batchesAreNotRecordedInHistory(isProduction: Bool) async throws {
        for replies in [[], [RecordedConnection.Reply.fails("('4')", with: Self.refused)]] {
            let connection = RecordedConnection(matching: .contains, replies: replies)
            let session = session(on: connection, isProduction: isProduction)
            defer { SessionStateTracker.shared.forget(sessionID: session.id) }

            let recorded = try await RecordedHistory.statements(of: session) {
                try await importFiveRows(on: session, presenter: RecordingPrompter(.typeExpectedName))
            }

            #expect(inserts(connection).count >= 3)
            #expect(recorded.map(\.sql) == [])
        }
    }

    // MARK: Inside a transaction that is already open

    /// The read of the table and the rows each run behind a savepoint of
    /// their own. Without one, a read the server refuses would leave the
    /// user's PostgreSQL transaction only able to roll back.
    @Test func aProductionImportJoinsTheOpenTransaction() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.fails("SELECT *")])
        let session = session(on: connection, driver: .postgres, dialect: PostgresDialect())
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let prompter = RecordingPrompter(.typeExpectedName)

        let result = try await importFiveRows(on: session, presenter: prompter)

        #expect(result.insertedRows == 5)
        #expect(prompter.prompts.count == 1)
        #expect(connection.statements.filter { !$0.hasPrefix("INSERT") } == [
            "SAVEPOINT berrydb_apply_1", Self.read, "ROLLBACK TO SAVEPOINT berrydb_apply_1",
            "RELEASE SAVEPOINT berrydb_apply_1",
            "SAVEPOINT berrydb_apply_2", "RELEASE SAVEPOINT berrydb_apply_2",
        ])
        #expect(SessionStateTracker.shared.state(for: session.id).hasOpenTransaction)
    }

    // MARK: Reading the first row

    /// T-SQL accepts OFFSET … FETCH only after an ORDER BY
    /// (https://learn.microsoft.com/en-us/sql/t-sql/queries/select-order-by-clause-transact-sql).
    @Test func sqlServerReadsOneRowWithAnOrderBy() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.transactSQL)])
        let session = session(on: connection, driver: .sqlserver, dialect: SQLServerDialect())
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        #expect(try await QueryService.contents(of: TableRef(name: "people"), on: session) == .empty)

        #expect(connection.statementsWithoutProbe == [
            "SELECT * FROM [people] ORDER BY (SELECT NULL) OFFSET 0 ROWS FETCH NEXT 1 ROWS ONLY",
        ])
    }

    /// PartiQL has no LIMIT clause, so there the connection stops the read.
    @Test func dynamoDBReadsOneRowThroughTheRowBudget() async throws {
        let connection = PagedConnection(columns: ["id"], rows: [[.int(1)], [.int(2)]])
        let session = session(on: connection, driver: .dynamodb, dialect: PartiQLDialect())

        #expect(try await QueryService.contents(of: TableRef(name: "people"), on: session) == .holdsRows)

        guard case .page(_, rowBudget: 1, offset: 0)? = connection.calls.first, connection.calls.count == 1 else {
            Issue.record("expected one read of one row, got \(connection.calls)")
            return
        }
    }

    /// The limit is added to text, and a name that reads like a LIMIT clause
    /// must not keep it away: the whole table would be read to find one row.
    @Test func aTableNamedLikeALimitIsReadWithOne() async throws {
        let connection = RecordedConnection(matching: .contains)
        let session = session(on: connection)

        #expect(try await QueryService.contents(of: TableRef(name: "credit limit log"), on: session) == .empty)

        #expect(connection.statements.last { $0.contains("credit") } == "SELECT * FROM \"credit limit log\" LIMIT 1")
    }
}

/// A CSV import on the server suites' sessions, run as on a production
/// connection. `CSVImporterTests` checks the same on a scripted connection,
/// which accepts any SQL; only a server shows that it accepts the read of one
/// row and what that read finds.
enum ProductionCSVImport {
    /// Imports `ids` into each of `columns` of `table` and returns the one
    /// question that was asked.
    static func prompt(
        importing ids: [Int], into table: String, columns: [String] = ["id"], on session: Session
    ) async throws -> WritePrompt {
        let production = Session(
            id: session.id, profileID: session.profileID, isProduction: true, config: session.config,
            connection: session.connection, capabilities: session.capabilities, dialect: session.dialect,
            driverDisplayName: session.driverDisplayName, tunnel: session.tunnel, recordHistory: session.recordHistory
        )
        let prompter = RecordingPrompter(.typeExpectedName)
        let result = try await CSVImporter.import(
            records: ids.enumerated().map { CSVParser.Record(line: $0.offset + 2, fields: ["\($0.element)"]) },
            into: TableRef(name: table), mapping: columns.map { .init(csvIndex: 0, tableColumn: $0) }, batchSize: 1,
            on: production, presenter: prompter
        )
        #expect(result == CSVImporter.Result(insertedRows: ids.count, failure: nil))
        #expect(prompter.prompts.count == 1)
        return try #require(prompter.prompts.first)
    }

    static func estimate(
        _ rowCount: Int, into table: String, _ contents: RowImportEstimate.TableContents
    ) -> WriteEstimate {
        .rowImport(RowImportEstimate(table: table, rowCount: rowCount, tableContents: contents))
    }
}
