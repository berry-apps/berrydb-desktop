import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Observation
import Testing

@testable import BerryCore
@testable import BerryUI

@MainActor
@Suite("Stop in the SQL editor")
struct EditorStopTests {
    enum Moment: CaseIterable { case answerArrived, resultComplete }

    /// Stop comes when the first statement has ended and the second has not
    /// begun.
    @Test(arguments: Moment.allCases)
    func nothingRunsAfterAStopBetweenTwoStatements(moment: Moment) async throws {
        let first = HeldStatement("DELETE")
        let connection = RecordedConnection(matching: .contains, hold: first.hold)
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .sqlite, name: "shop"),
            connection: connection, capabilities: Capabilities(), dialect: SQLiteDialect(),
            driverDisplayName: "SQLite", tunnel: nil, recordHistory: false
        )
        let document = EditorDocument(title: "Two", text: "DELETE FROM t WHERE a = 1; INSERT INTO t VALUES (1)")
        document.run(.all, on: session, presenter: GateTestPrompter(.approve))
        try await until { await !document.results.isEmpty }
        let buffer = try #require(document.results.first?.buffer)
        withObservationTracking {
            switch moment {
            case .answerArrived: _ = buffer.stats
            case .resultComplete: _ = buffer.state
            }
        } onChange: {
            Task(priority: .high) { @MainActor in document.cancel(session: nil) }
        }
        first.release()
        try await until { await !document.isRunning }
        #expect(buffer.state == .complete)
        #expect(!connection.statements.contains { $0.contains("INSERT") })

        // The next run is not a stopped one.
        document.run(.all, on: session, presenter: GateTestPrompter(.approve))
        try await until { await !document.isRunning }
        #expect(connection.statements.contains { $0.contains("INSERT") })
    }
}
