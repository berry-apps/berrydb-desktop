import BerryCore
import BerryCredentials
import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryUI

/// "Save for Replay" on a write statement, through the workspace, on a real
/// PostgreSQL server from `BERRYDB_TEST_POSTGRES`.
///
/// `WorkspaceViewModel.saveQueryReplay` captures a plan by sending
/// `explainPrefix(analyze: true)` and the statement on the session's own
/// connection; for PostgreSQL that is `EXPLAIN (ANALYZE, BUFFERS)`.
/// `EXPLAIN ANALYZE` runs the statement it plans
/// (https://www.postgresql.org/docs/current/sql-explain.html). Observed on
/// PostgreSQL 16: an `INSERT` saved for replay writes its row a second time,
/// so the row count rises by two over the run and the save.
///
/// The doc comment of `saveQueryReplay` describes that second run as
/// intended, behind the same confirmation as running the statement again by
/// hand, so whether a write should be saved this way is not settled. The save
/// runs in a known-issue block; a row count that rises by exactly one over
/// the run and the save fails the test with "known issue was not recorded".
/// Connecting, creating the table and the user's own run stay outside the
/// block.
@MainActor
@Suite("Postgres Save for Replay reproduction", .serialized, .enabled(if: TestServer.postgres != nil))
struct PostgresSaveForReplayReproductionTests {
    @Test func savingAWriteForReplayRunsItOnce() async throws {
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
            try await Self.exec("CREATE TABLE \(table) (id serial PRIMARY KEY, note text)", on: observer)
            await vm.connect(profile: profile)
            let session = try #require(vm.session)
            #expect(vm.activeProfileID == profile.id)
            #expect(vm.intelligenceEntitled)
            #expect(session.capabilities.explain)

            let sql = "INSERT INTO \(table) (note) VALUES ('saved')"
            let before = try await Self.count(table, on: observer)
            // The user's own run, through the editor's run path.
            let document = EditorDocument(title: "Replay", text: sql)
            document.run(.all, on: session)
            while document.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
            if case .failed(let message) = document.results.last?.buffer.state {
                throw ConformanceFailure("the run failed: \(message)")
            }
            let afterRun = try await Self.count(table, on: observer)
            print("PostgresSaveForReplayReproductionTests: rows before \(before), after the run \(afterRun)")
            try #require(afterRun == before + 1)

            try await withKnownIssue("Save for Replay runs a write statement again") {
                let comparison = await vm.saveQueryReplay(sql: sql, durationMS: 5)
                let afterSave = try await Self.count(table, on: observer)
                print("PostgresSaveForReplayReproductionTests: rows after the save \(afterSave), comparison \(String(describing: comparison))")
                if afterSave != before + 1 {
                    // BerryAI makes String a LocalizedError, so a bare string
                    // here would pick the error overload of Issue.record and
                    // carry no comment for the matcher below.
                    Issue.record(Comment(rawValue: "symptom: rows rose by \(afterSave - before) over the run and the save, not by 1"))
                }
            } matching: { issue in
                issue.comments.contains { $0.rawValue.hasPrefix("symptom:") }
            }
        } catch {
            failure = error
        }
        vm.disconnect()
        KeychainService.deleteSecrets(profileID: profile.id)
        _ = try? await Self.exec("DROP TABLE IF EXISTS \(table)", on: observer)
        await observer.close()
        if let failure { throw failure }
    }

    private static func exec(_ sql: String, on connection: PostgresDriverConnection) async throws {
        for try await _ in connection.execute(sql) {}
    }

    private static func count(_ table: String, on connection: PostgresDriverConnection) async throws -> Int64 {
        var value: BerryValue?
        for try await event in connection.execute("SELECT count(*) FROM \(table)") {
            if case .rows(let rows) = event { value = rows.first?.first }
        }
        guard case .int(let count) = value else { throw ConformanceFailure("count(*) returned \(String(describing: value))") }
        return count
    }
}
