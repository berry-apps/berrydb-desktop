import BerryDriverKit
import BerryDriverSQLServer
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore

/// Every app path that wraps its statements in a transaction opens and ends it
/// with the statements of the session dialect. A path that sent a fixed
/// `BEGIN` failed on SQL Server, where a plain `BEGIN` starts a `BEGIN...END`
/// block, not a transaction. These tests run each path on a recorded
/// connection with the SQL Server dialect, so they need no server;
/// `SQLServerAppTransactionTests` runs the same paths on a real one.
@Suite("Transaction statement of each write path")
struct TransactionStatementTests {
    private static let begin = "BEGIN TRANSACTION"

    private func session(on connection: RecordedConnection) -> Session {
        Session(
            id: UUID(), profileID: nil, isProduction: false,
            config: ConnectionConfig(driver: .sqlserver, name: "recorded"),
            connection: connection,
            capabilities: Capabilities(transactions: true), dialect: SQLServerDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
    }

    /// The first statement opens the transaction and the last commits it.
    private func expectWrapped(_ statements: [String]) {
        #expect(statements.first == Self.begin)
        #expect(statements.last == "COMMIT TRANSACTION")
        #expect(!statements.contains("BEGIN"))
    }

    @Test func changeSetApply() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.transactSQL)])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        var changes = ChangeSet(table: TableRef(name: "t"), pkColumns: ["id"])
        changes.stageInsert(values: ["id": .int(1)])

        try await changes.apply(on: session)

        expectWrapped(connection.statementsWithoutProbe)
    }

    @Test func tableAlterationApply() async throws {
        let table = TableDetail(
            ref: TableRef(name: "t"),
            columns: [ColumnInfo(name: "id", declaredType: "int", isNullable: false, defaultValue: nil, isPrimaryKey: true)],
            indexes: [], foreignKeys: []
        )
        let connection = RecordedConnection(
            matching: .contains, replies: [.noTransactionIsOpen(.transactSQL)], tableDetail: table
        )
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let original = TableDesign(detail: table)
        var edited = original
        edited.columns.append(ColumnDesign(name: "added", type: "INT"))

        try await TableAlteration(original: original, edited: edited, driver: .sqlserver).apply(on: session)

        expectWrapped(connection.statementsWithoutProbe)
    }

    @Test func tableDesignApply() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.transactSQL)])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        try await TableDesign(name: "t", columns: [
            ColumnDesign(name: "id", type: "INT", isNullable: false, isPrimaryKey: true),
        ]).apply(on: session)

        expectWrapped(connection.statementsWithoutProbe)
    }

    @Test func userDesignApply() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.transactSQL)])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        try await UserDesign(username: "someone", password: "Berry-1").apply(on: session)

        expectWrapped(connection.statementsWithoutProbe)
    }

    @Test func csvImport() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.transactSQL)])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let result = try await CSVImporter.import(
            records: [CSVParser.Record(line: 2, fields: ["1"])],
            into: TableRef(name: "t"),
            mapping: [CSVImporter.ColumnMapping(csvIndex: 0, tableColumn: "id")],
            on: session
        )

        #expect(result.failure == nil)
        expectWrapped(connection.statementsWithoutProbe)
    }

    /// The batch fails, so the importer replays it one record at a time in a
    /// second transaction that it always rolls back.
    @Test func csvImportReplayOfAFailedBatch() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [
            .noTransactionIsOpen(.transactSQL),
            .fails("INSERT", with: DriverError.queryFailed(message: "duplicate key", code: nil)),
        ])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }

        let result = try await CSVImporter.import(
            records: [CSVParser.Record(line: 2, fields: ["1"])],
            into: TableRef(name: "t"),
            mapping: [CSVImporter.ColumnMapping(csvIndex: 0, tableColumn: "id")],
            on: session
        )

        #expect(result.failure?.line == 2)
        let statements = connection.statementsWithoutProbe
        #expect(statements.filter { $0 == Self.begin }.count == 2)
        #expect(statements.filter { $0 == "ROLLBACK TRANSACTION" }.count == 2)
        #expect(!statements.contains("BEGIN"))
    }

    @MainActor
    @Test func transactionControllerBegin() async throws {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.transactSQL)])
        let session = session(on: connection)
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let controller = TransactionController()
        controller.autoCommit = false

        #expect(await controller.beginIfNeeded(session: session))
        #expect(await controller.commit(session: session))
        #expect(await controller.begin(session: session))

        #expect(connection.statementsWithoutProbe == [Self.begin, "COMMIT TRANSACTION", Self.begin])
    }
}
