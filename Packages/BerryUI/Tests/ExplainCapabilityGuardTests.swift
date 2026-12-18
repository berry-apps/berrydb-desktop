@testable import BerryCore
import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryUI

/// The editor's Explain and the plan captured by Save for Replay build their
/// statement from the dialect's EXPLAIN prefix, which on a driver without
/// EXPLAIN is not a plan request the server understands. Each case also runs
/// with the capability on, so an empty recording means the guard stopped the
/// statement and not that the path never reached the connection.
@MainActor
@Suite("Explain is refused without the capability")
struct ExplainCapabilityGuardTests {
    private func recordedSession(explain: Bool) -> (Session, RecordedConnection) {
        let connection = RecordedConnection(matching: .contains)
        let session = Session(
            id: UUID(), profileID: UUID(), isProduction: false,
            config: ConnectionConfig(driver: .postgres, name: "recorded"),
            connection: connection, capabilities: Capabilities(explain: explain), dialect: TestSQLDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        return (session, connection)
    }

    @Test func editorExplainSendsNothingWithoutTheCapability() async {
        let (refused, refusedConnection) = recordedSession(explain: false)
        let document = EditorDocument(title: "Plan", text: "SELECT 1")

        document.explain(on: refused)

        #expect(!document.isRunning)
        #expect(refusedConnection.statements.isEmpty)

        let (allowed, _) = recordedSession(explain: true)
        document.explain(on: allowed)
        #expect(document.isRunning)
    }

    @Test func replayPlanSendsNothingWithoutTheCapability() async {
        let (refused, refusedConnection) = recordedSession(explain: false)
        let plan = await WorkspaceViewModel.explainAnalyzePlanJSON(sql: "SELECT 1", session: refused)
        #expect(plan == nil)
        #expect(refusedConnection.statements.isEmpty)

        let (allowed, allowedConnection) = recordedSession(explain: true)
        _ = await WorkspaceViewModel.explainAnalyzePlanJSON(sql: "SELECT 1", session: allowed)
        #expect(allowedConnection.statements == ["EXPLAIN ANALYZE SELECT 1"])
    }
}
