import BerryCore
import BerryCredentials
import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryUI

/// "Save for Replay" on write statements, through the workspace, on a real
/// PostgreSQL server from `BERRYDB_TEST_POSTGRES`.
///
/// A save used to capture a plan by sending `EXPLAIN (ANALYZE, BUFFERS)` and
/// the statement on the session's own connection, and `EXPLAIN ANALYZE` runs
/// the statement it plans
/// (https://www.postgresql.org/docs/current/sql-explain.html). Observed on
/// PostgreSQL 16 with that code: an `INSERT` saved for replay wrote its row
/// a second time. A save now takes the plan on another connection, which the
/// server keeps read-only, and has it measured for a read only, so each write
/// below changes the table once, over its run and its save together. A second
/// connection reads the table, so the check does not depend on the session
/// under test.
@MainActor
@Suite("Postgres Save for Replay", .serialized, .enabled(if: TestServer.postgres != nil))
struct PostgresSaveForReplayTests {
    /// A stored snapshot with no earlier one of the same statement.
    private static let firstSave = ReplaySaveOutcome.saved(comparison: nil, plan: .estimated)

    @Test func savingAWriteForReplayRunsItOnce() async throws {
        try await Self.withWorkspace { vm, session, store, table, observer in
            let insert = "INSERT INTO \(table) (note, hits) VALUES ('saved', 0)"
            let rowsBefore = try await Self.integer("SELECT count(*) FROM \(table)", on: observer)
            let insertOutcome = try await Self.runThenSave(insert, in: vm, session: session, store: store)
            let rowsAfter = try await Self.integer("SELECT count(*) FROM \(table)", on: observer)
            #expect(rowsAfter == rowsBefore + 1)
            #expect(insertOutcome == Self.firstSave)

            // A statement that is not idempotent and that the write guard
            // lets through without a prompt off production.
            let update = "UPDATE \(table) SET hits = hits + 1 WHERE note = 'saved'"
            let updateOutcome = try await Self.runThenSave(update, in: vm, session: session, store: store)
            let hits = try await Self.integer("SELECT sum(hits) FROM \(table)", on: observer)
            #expect(hits == 1)
            #expect(updateOutcome == Self.firstSave)
        }
    }

    /// The measured plan is of the text that ran, with its row limit. The
    /// text of the second statement looks like a read and calls a function
    /// that writes, which the read-only connection refuses, so its plan is
    /// the forecast.
    @Test func savingAReadForReplayStoresAMeasuredPlan() async throws {
        try await Self.withWorkspace { vm, session, store, table, observer in
            try await Self.exec("INSERT INTO \(table) (note, hits) VALUES ('kept', 0)", on: observer)
            let read = "SELECT * FROM \(table)"
            let outcome = try await Self.runThenSave(read, in: vm, session: session, store: store)
            #expect(outcome == .saved(comparison: nil, plan: .actual))
            let stored = try Self.snapshots(of: read, session: session, store: store)
            #expect(stored.map(\.planKind) == [.actual])
            let plan = try KeptPlan(stored: #require(stored.first?.keptPlan))
            let graph = try plan.read().graph
            #expect(graph.kind == .actual && graph.steps.map(\.nativeName) == ["Limit", "Seq Scan"])
            #expect(plan.serverVersion?.isEmpty == false && plan.database != nil)

            let function = "\(table)_hit"
            try await Self.exec(
                "CREATE FUNCTION \(function)() RETURNS int LANGUAGE sql AS 'UPDATE \(table) SET hits = hits + 1; SELECT 1'",
                on: observer
            )
            do {
                let writing = "SELECT \(function)()"
                let outcome = try await Self.runThenSave(writing, in: vm, session: session, store: store)
                #expect(outcome == Self.firstSave)
                #expect(try await Self.integer("SELECT sum(hits) FROM \(table)", on: observer) == 1)
            } catch {
                Issue.record(error)
            }
            try await Self.exec("DROP FUNCTION \(function)()", on: observer)
        }
    }

    /// Connects a workspace to the server and gives `body` a table of its own
    /// with the columns `id`, `note` and `hits`.
    private static func withWorkspace(
        _ body: (
            WorkspaceViewModel, Session, BerryStore, _ table: String, _ observer: PostgresDriverConnection
        ) async throws -> Void
    ) async throws {
        DriverRegistry.register(PostgresDriver.self)
        let server = try #require(TestServer.postgres)
        let observer = try await PostgresDriverConnection(config: ConnectionConfig(
            driver: .postgres, name: "observer", host: server.host, port: server.port,
            username: server.username, password: server.password, database: server.database
        ))
        let table = "berry_replay_\(String(UUID().uuidString.prefix(8)).lowercased())"
        let profile = ConnectionProfile(
            driverID: "postgres", name: "replay",
            host: server.host, port: server.port,
            username: server.username, database: server.database
        )
        let vm = try WorkspaceViewModel(
            storePath: NSTemporaryDirectory() + "berry-replay-store-\(UUID().uuidString).sqlite"
        )
        // Saved only once nothing before the cleanup below can throw, so a
        // failed setup leaves no Keychain item behind.
        KeychainService.savePassword(server.password, kind: .database, profileID: profile.id)
        var failure: (any Error)?
        do {
            try await exec("CREATE TABLE \(table) (id serial PRIMARY KEY, note text, hits integer)", on: observer)
            await vm.connect(profile: profile)
            let session = try #require(vm.session)
            let store = try #require(vm.store)
            #expect(vm.activeProfileID == profile.id)
            #expect(vm.intelligenceEntitled)
            #expect(session.capabilities.explain)
            try await body(vm, session, store, table, observer)
        } catch {
            failure = error
        }
        vm.disconnect()
        KeychainService.deleteSecrets(profileID: profile.id)
        _ = try? await exec("DROP TABLE IF EXISTS \(table)", on: observer)
        await observer.close()
        if let failure { throw failure }
    }

    /// Runs `sql` through the editor's run path, as a user does, then saves
    /// the finished result for replay. History must not grow over the save.
    /// `QueryService.historySink` is process-wide and every view model a
    /// suite creates replaces it, so it is pointed at this store first; a
    /// statement recorded elsewhere can only make that comparison pass, and
    /// the table read by the second connection is what decides the test.
    private static func runThenSave(
        _ sql: String, in vm: WorkspaceViewModel, session: Session, store: BerryStore
    ) async throws -> ReplaySaveOutcome {
        QueryService.historySink = StoreHistorySink(store: store)
        let document = EditorDocument(title: "Replay", text: sql)
        document.run(.all, on: session)
        while document.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
        let result = try #require(document.results.last)
        if case .failed(let message) = result.buffer.state {
            throw ConformanceFailure("the run failed: \(message)")
        }
        let stats = try #require(result.buffer.stats)
        let profileID = try #require(session.profileID)
        let historyBefore = try store.history(for: .profile(profileID)).count

        let outcome = await vm.saveQueryReplay(
            sql: result.sql, durationMS: Double(stats.duration.components.seconds) * 1000, origin: result.origin,
            rowLimit: result.rowLimit, database: result.buffer.database
        )

        #expect(try store.history(for: .profile(profileID)).count == historyBefore)
        return outcome
    }

    private static func snapshots(
        of sql: String, session: Session, store: BerryStore
    ) throws -> [QueryReplaySnapshotRecord] {
        let profileID = try #require(session.profileID)
        return try store.queryReplaySnapshots(profileID: profileID, queryHash: QueryReplayRecord.hash(of: sql))
    }

    private static func exec(_ sql: String, on connection: PostgresDriverConnection) async throws {
        for try await _ in connection.execute(sql) {}
    }

    private static func integer(_ sql: String, on connection: PostgresDriverConnection) async throws -> Int64 {
        var value: BerryValue?
        for try await event in connection.execute(sql) {
            if case .rows(let rows) = event { value = rows.first?.first }
        }
        guard case .int(let number) = value else {
            throw ConformanceFailure("\(sql) returned \(String(describing: value))")
        }
        return number
    }
}
