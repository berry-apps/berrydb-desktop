import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import Foundation
import Testing

@testable import BerryUI

/// Where a result's rows came from decides whether Save for Replay is
/// offered: rows stored with an artifact complete with a duration of zero
/// and were not run on this connection, so there is no run to keep.
@MainActor
@Suite("EditorResult origin")
struct EditorResultTests {
    private func sqliteSession() async throws -> Session {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berry-editor-result-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        return try await ConnectionManager().open(.sqlite(path: path))
    }

    private func run(_ sql: String, on session: Session) async throws -> EditorResult {
        let document = EditorDocument(title: "Run", text: sql)
        document.run(.all, on: session)
        while document.isRunning { try await Task.sleep(nanoseconds: 10_000_000) }
        return try #require(document.results.last)
    }

    @Test func snapshotResultHasSnapshotOrigin() async throws {
        let document = EditorDocument(title: "Reopened", text: "SELECT 1")

        document.loadSnapshotResults([(sql: "SELECT 1", columns: ["a"], rows: [["1"]])])
        let result = try #require(document.results.last)
        await result.buffer.waitUntilFinished()

        #expect(result.origin == .snapshot)
        // The stored rows complete like a run, with a duration of zero, so
        // the statistics alone do not tell the two apart.
        #expect(result.buffer.stats?.duration == .zero)
        #expect(!result.offersSaveForReplay)
    }

    @Test func runResultHasRunOriginAndOffersSaveForReplay() async throws {
        let session = try await sqliteSession()

        let result = try await run("SELECT 1", on: session)

        #expect(result.origin == .run)
        #expect(result.buffer.stats != nil)
        #expect(result.offersSaveForReplay)
        await session.connection.close()
    }

    @Test func failedRunOffersNoSaveForReplay() async throws {
        let session = try await sqliteSession()

        let result = try await run("SELECT * FROM no_such_table", on: session)

        #expect(result.origin == .run)
        #expect(result.buffer.stats == nil)
        #expect(!result.offersSaveForReplay)
        await session.connection.close()
    }
}
