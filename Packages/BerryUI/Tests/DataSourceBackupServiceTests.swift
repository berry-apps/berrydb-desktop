import BerryCore
import BerryDataSourceKit
import Foundation
import Testing

@testable import BerryUI

/// Restoring a backup bundle into a document store: what it asks first and
/// what it reports about documents that were not restored.
@Suite("DataSourceBackupService restore")
struct DataSourceBackupServiceTests {
    /// A bundle with one collection, `users`, holding `lines`. The caller
    /// removes the returned directory.
    private func makeBundle(lines: [String]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("berry-restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let manifest = DataSourceBackupService.Manifest(
            kind: "document", driver: "MongoDB", createdAt: "2026-01-01T00:00:00Z",
            collections: [.init(name: "users", vectorSize: nil, distance: nil)]
        )
        try JSONEncoder().encode(manifest).write(to: url.appendingPathComponent("manifest.json"))
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url.appendingPathComponent("users.ndjson"))
        return url
    }

    @Test func restoreReportsFailedInserts() async throws {
        let bundle = try makeBundle(lines: [
            #"{"name": "ann"}"#,
            "this is not JSON",
            #"{"reject": 1}"#,
            "",
            #"{"name": "bob"}"#,
        ])
        defer { try? FileManager.default.removeItem(at: bundle) }
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: false)

        let result = try await DataSourceBackupService.restore(session: session, from: bundle, presenter: nil)

        #expect(result.collections == 1)
        #expect(result.documents == 2)
        #expect(result.failed == 2)
        #expect(result.failures.count == 2)
        #expect(result.failures.first?.contains("users") == true)
        #expect(result.failures.first?.contains("2") == true)
        #expect(result.failures.last?.contains("3") == true)
        #expect(result.failures.last?.contains("rejected by the server") == true)
        #expect(await connection.writes.count == 2)

        let summary = DataSourceBackupService.summary(of: result)
        let clean = DataSourceBackupService.RestoreResult(collections: 1, documents: 2)
        #expect(summary != DataSourceBackupService.summary(of: clean))
        #expect(summary.hasPrefix(DataSourceBackupService.summary(of: clean)))
        for failure in result.failures { #expect(summary.contains(failure)) }
    }

    /// A bundle that fails throughout is counted in full while only the
    /// first failures are kept.
    @Test func restoreKeepsOnlyTheFirstFailureMessages() async throws {
        let count = DataSourceBackupService.failureListLimit + 5
        let bundle = try makeBundle(lines: Array(repeating: "not JSON", count: count))
        defer { try? FileManager.default.removeItem(at: bundle) }
        let session = GateTestSessions.dataSource(GateTestDataSourceConnection(), isProduction: false)

        let result = try await DataSourceBackupService.restore(session: session, from: bundle, presenter: nil)

        #expect(result.documents == 0)
        #expect(result.failed == count)
        #expect(result.failures.count == DataSourceBackupService.failureListLimit)
    }

    /// On production the bundle is approved once, by typing the
    /// connection's name, and no document asks again.
    @Test func restoreOnProductionAsksOnceForTheConnectionName() async throws {
        let bundle = try makeBundle(lines: [#"{"name": "ann"}"#, #"{"name": "bob"}"#])
        defer { try? FileManager.default.removeItem(at: bundle) }
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)
        let prompter = GateTestPrompter(.approve)

        let result = try await DataSourceBackupService.restore(session: session, from: bundle, presenter: prompter)

        #expect(result.documents == 2)
        #expect(result.failed == 0)
        #expect(prompter.levels == [
            .typedConfirm(
                objectName: GateTestSessions.connectionName,
                reason: .scriptOnProduction(name: bundle.lastPathComponent)
            ),
        ])
        #expect(await connection.createdCollections == ["users"])
        #expect(await connection.writes.count == 2)
    }

    @Test func declinedRestoreOnProductionWritesNothing() async throws {
        let bundle = try makeBundle(lines: [#"{"name": "ann"}"#])
        defer { try? FileManager.default.removeItem(at: bundle) }
        let connection = GateTestDataSourceConnection()
        let session = GateTestSessions.dataSource(connection, isProduction: true)

        await #expect(throws: WriteNotApprovedError.self) {
            try await DataSourceBackupService.restore(
                session: session, from: bundle, presenter: GateTestPrompter(.decline)
            )
        }
        #expect(await connection.createdCollections.isEmpty)
        #expect(await connection.writes.isEmpty)
    }
}
