@testable import BerryCore
import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryUI

/// The editor's Explain builds its statement from the dialect's EXPLAIN
/// prefix, which on a driver without EXPLAIN is not a plan request the
/// server understands. The case also runs with the capability on, so an
/// empty recording means the guard stopped the statement and not that the
/// path never reached the connection.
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
}

/// Explain in the editor puts EXPLAIN before the text at the cursor, and the
/// server can read the start of that text as options that run the statement
/// (https://www.postgresql.org/docs/current/sql-explain.html).
@MainActor
@Suite("Explain in the editor asks before it runs a write")
struct EditorExplainWriteTests {
    private final class Declines: WritePrompter, @unchecked Sendable {
        private let lock = NSLock()
        private var shown: [String] = []

        /// The text of every operation the prompts showed.
        var asked: [String] { lock.withLock { shown } }

        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            lock.withLock { shown += prompt.operations.map(\.display) }
            return .declined
        }
    }

    /// What Explain sent to a production PostgreSQL session, and what it
    /// asked about, with every prompt declined.
    private func explain(_ text: String) async -> (sent: [String], asked: [String]) {
        let connection = RecordedConnection(matching: .contains, replies: [.noTransactionIsOpen(.postgres)])
        let session = Session(
            id: UUID(), profileID: UUID(), isProduction: true,
            config: ConnectionConfig(driver: .postgres, name: "recorded"),
            connection: connection, capabilities: Capabilities(transactions: true, explain: true),
            dialect: PostgresDialect(), driverDisplayName: "Recorded", tunnel: nil, recordHistory: false
        )
        defer { SessionStateTracker.shared.forget(sessionID: session.id) }
        let prompter = Declines()
        let document = EditorDocument(title: "Plan", text: text)
        document.explain(on: session, presenter: prompter)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(20)
        while document.isRunning, clock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(!document.isRunning)
        return (connection.statements.filter { $0.contains("EXPLAIN") }, prompter.asked)
    }

    @Test(arguments: [
        #"("analyze") UPDATE t SET a = 1 WHERE id = 1"#,
        "EXECUTE saved(nextval('s'))",
        "ANALYZE UPDATE t SET a = 1 WHERE id = 1",
    ])
    func aTextThatRunsAWriteIsAskedAbout(text: String) async {
        let (sent, asked) = await explain(text)

        #expect(sent.isEmpty)
        #expect(asked == ["EXPLAIN \(text)"])
    }

    @Test(arguments: [
        "UPDATE t SET a = 1 WHERE id = 1", "(COSTS off) DELETE FROM t", "EXECUTE saved(1)", "SELECT * FROM t",
    ])
    func aPlanOfAWriteIsNot(text: String) async {
        let (sent, asked) = await explain(text)

        #expect(sent == ["EXPLAIN \(text)"])
        #expect(asked.isEmpty)
    }
}
