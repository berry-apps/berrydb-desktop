@testable import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryGraph

/// Query Analyzer end-to-end: runs real EXPLAIN
/// against an in-process SQLite database and confirms the full-scan signal flips
/// once a covering index exists. Deterministic — no Docker.
@Suite("Plan harvester on SQLite")
struct PlanHarvesterTests {
    private func makeSession() async throws -> Session {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-plan-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        let session = try await ConnectionManager().open(.sqlite(path: path))
        try await drain("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT)", on: session)
        try await drain("INSERT INTO users (id, email) VALUES (1, 'a'), (2, 'b')", on: session)
        return session
    }

    private func drain(_ sql: String, on session: Session) async throws {
        for try await _ in session.connection.execute(sql) {}
    }

    @Test func flagsFullScanUntilIndexed() async throws {
        let session = try await makeSession()
        defer { Task { await session.connection.close() } }

        let query = "SELECT * FROM users WHERE email = 'a'"

        // No index on email → EXPLAIN QUERY PLAN reports a full scan.
        let before = await PlanHarvester.analyze(statements: [query], session: session) { .run }.insights
        let scan = before.first { $0.id == "query.full_scan.users" }
        #expect(scan?.severity == .warning)
        #expect(scan?.category == .query)

        // Add the index → the same query now rides it, so no finding.
        try await drain("CREATE INDEX idx_users_email ON users (email)", on: session)
        let after = await PlanHarvester.analyze(statements: [query], session: session) { .run }.insights
        #expect(after.first { $0.id == "query.full_scan.users" } == nil)
    }

    @Test func skipsNonSelectWorkload() async throws {
        let session = try await makeSession()
        defer { Task { await session.connection.close() } }

        let result = await PlanHarvester.analyze(
            statements: ["INSERT INTO users (id, email) VALUES (3, 'c')"], session: session
        ) { .run }
        #expect(result.insights.isEmpty)
    }

    /// A session whose statements a `RecordedConnection` answers with no
    /// rows, so a test sees every probe the harvester sends.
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

    @Test func rechecksPolicyBeforeEachProbe() async throws {
        let (session, connection) = recordedSession(explain: true)
        let asked = Counter()

        // The user opens a transaction after the first probe.
        let result = await PlanHarvester.analyze(
            statements: ["SELECT * FROM a", "SELECT * FROM b", "SELECT * FROM c"], session: session
        ) {
            asked.increment() == 1 ? .run : .skip(.sessionHoldsHiddenState)
        }

        #expect(asked.value == 2)
        #expect(connection.statements == ["EXPLAIN SELECT * FROM a"])
        #expect(result.skipped == .sessionHoldsHiddenState)
    }

    /// A probe is sent without anyone asking for it, so a text whose EXPLAIN
    /// would do more than plan, such as one with a second statement, is
    /// left out.
    @Test func sendsNoProbeThatWouldRunAWrite() async throws {
        let (session, connection) = recordedSession(explain: true)

        _ = await PlanHarvester.analyze(
            statements: ["SELECT 1; UPDATE a SET x = 1", "SELECT 1 DELETE FROM a", "SELECT * FROM b"], session: session
        ) { .run }

        #expect(connection.statements == ["EXPLAIN SELECT * FROM b"])
    }

    @Test func skipsSessionWithoutExplainCapability() async throws {
        let (session, connection) = recordedSession(explain: false)

        let result = await PlanHarvester.analyze(statements: ["SELECT * FROM a"], session: session) { .run }

        #expect(connection.statements.isEmpty)
        #expect(result.skipped == .planUnsupported)
        #expect(result.insights.isEmpty)
    }
}

/// Counts calls from the harvester's `@Sendable` policy closure.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    /// The count after this call.
    func increment() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}
