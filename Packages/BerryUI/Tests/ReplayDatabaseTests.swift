import BerryDriverKit
import BerryDriverTestKit
import BerryGraph
import Foundation
import GRDB
import SwiftUI
import Testing

@testable import BerryCore
@testable import BerryStore
@testable import BerryUI

@MainActor
@Suite("Replay in several databases")
struct ReplayDatabaseTests {
    private let store: BerryStore
    private let profileID = UUID()
    private let sql = "UPDATE t SET a = 1"

    init() throws { store = try BerryStore(path: ":memory:") }

    /// The time of the run the save was compared with, nil for a first save.
    private func save(
        _ durationMS: Double, in database: StatementDatabase, sameNames: Bool = false,
        openedIn: StatementDatabase = .unknown, own: StatementDatabase? = nil
    ) async throws -> Double? {
        let main = RecordedConnection(matching: .contains), side = RecordedConnection(matching: .contains)
        let plans = SplitPlans(main: main, side: side)
        var session = plans.session
        session.openedIn = openedIn
        let outcome = await WorkspaceViewModel.saveQueryReplay(
            sql: sql, durationMS: durationMS, origin: .run, rowLimit: nil, database: database, entitled: true,
            session: session, router: plans.router, profileID: profileID, store: store, ownDatabase: own,
            isSameDatabase: { sameNames && $0.lowercased() == $1.lowercased() }
        )
        #expect(main.calls.isEmpty)
        await plans.router.closeAll()
        guard case .saved(let comparison, _) = outcome else {
            Issue.record("\(outcome)")
            return nil
        }
        return comparison?.earlier.durationMS
    }

    private func saveAsEarlierVersion(_ durationMS: Double) throws {
        try store.saveQueryReplaySnapshot(QueryReplaySnapshotRecord(
            profileID: profileID, queryHash: QueryReplayRecord.hash(of: sql), sql: sql, ts: Date(), durationMS: durationMS
        ))
    }

    @Test func eachDatabaseHasASeriesOfItsOwn() async throws {
        #expect(try await save(1, in: .named("test")) == nil)
        #expect(try await save(2, in: .named("live")) == nil)
        #expect(try await save(3, in: .named("test")) == 1)
        #expect(try await save(4, in: .named("live")) == 2)
        // Nothing says which of the two it is.
        #expect(try await save(5, in: .unknown) == nil)
        #expect(try await save(6, in: .unknown) == nil)
        #expect(try await save(7, in: .none) == nil)
        #expect(try await save(8, in: .none) == 7)
    }

    @Test func theServerDecidesWhetherTwoSpellingsAreOneDatabase() async throws {
        #expect(try await save(1, in: .named("Shop")) == nil)
        #expect(try await save(2, in: .named("shop")) == nil)
        #expect(try await save(3, in: .named("SHOP"), sameNames: true) == 2)
    }

    @Test func aRunOfAnEarlierVersionCountsAsOneOfTheConnectionsOwnDatabase() async throws {
        try saveAsEarlierVersion(1)
        let own = StatementDatabase.named("shop")
        let stored = try store.queryReplaySnapshots(profileID: profileID, queryHash: QueryReplayRecord.hash(of: sql))
        func previous(in database: StatementDatabase, own: StatementDatabase) async -> Double? {
            await WorkspaceViewModel.previousRun(in: database, among: stored, ownDatabase: own, isSameDatabase: { $0 == $1 })?.durationMS
        }
        #expect(await previous(in: own, own: own) == 1)
        #expect(await previous(in: .named("other"), own: own) == nil)
        #expect(await previous(in: .unknown, own: own) == nil)
        #expect(await previous(in: .none, own: .none) == 1)
        #expect(await previous(in: own, own: .unknown) == nil)
    }

    /// In a window of another database the session opened there, and not in
    /// the connection's own one.
    @Test func aRunOfAnEarlierVersionIsNoneOfAnotherWindows() async throws {
        try saveAsEarlierVersion(1)
        let archive = StatementDatabase.named("archive")
        #expect(try await save(2, in: archive, openedIn: archive, own: .unknown) == nil)
        #expect(try await save(3, in: archive, openedIn: archive, own: .unknown) == 2)
    }

    /// The history and the saved runs of release 1.2.2 stay as they were.
    @Test func earlierEntriesStayWithoutADatabase() throws {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try SQLiteVecExtension.install(into: db) }
        let queue = try DatabaseQueue(configuration: configuration)
        try BerryStore.migrator.migrate(queue, upTo: "v38-file-bookmarks")
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO query_history (id, profileID, sql, startedAt, durationMS, status) VALUES (?, ?, 'SELECT 1', ?, 5, 'success')
                """, arguments: [UUID(), profileID, at])
            try db.execute(sql: """
                INSERT INTO query_replay (id, profileID, queryHash, sql, ts, durationMS) VALUES (?, ?, 'h', 'SELECT 1', ?, 5)
                """, arguments: [UUID(), profileID, at])
        }
        try BerryStore.migrator.migrate(queue)
        let (entries, runs) = try queue.read { db in
            (try QueryHistoryEntry.fetchAll(db), try QueryReplaySnapshotRecord.fetchAll(db))
        }
        #expect(entries.map(\.sql) == ["SELECT 1"] && entries.map(\.databaseName) == [nil])
        #expect(runs.count == 1 && runs[0].databaseName == nil && runs[0].isDatabaseKnown == nil)
    }

    @Test func oneRowIsNotSeveral() {
        #expect(HistoryView.rows(1) == "1 row")
        #expect(HistoryView.rows(0) == "0 rows" && HistoryView.rows(12) == "12 rows")
    }
}

@MainActor
@Suite("Query history pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct HistoryPictures {
    @Test func entriesWithAndWithoutADatabase() async throws {
        func entry(_ sql: String, _ database: String?, status: String = "success", error: String? = nil) -> QueryHistoryEntry {
            QueryHistoryEntry(
                profileID: nil, sql: sql, startedAt: Date(timeIntervalSince1970: 1_797_000_000), durationMS: 12, status: status,
                rowCount: error == nil ? 1 : nil, errorMessage: error, databaseName: database
            )
        }
        let entries = [
            entry("SELECT count(*) FROM orders", "shop_live"), entry("SELECT count(*) FROM orders", "shop_test"),
            entry("CALL refresh_totals()", nil), entry("SELECT * FROM ordrs", "shop_test", status: "failed", error: "Table 'shop_test.ordrs' doesn't exist"),
            entry("SELECT 1", "a_warehouse_with_a_name_that_is_much_longer_than_the_others"),
        ]
        for (name, width) in [("query-history", 800.0), ("query-history-narrow", 460.0)] {
            try await ViewSnapshot.write(name, size: CGSize(width: width, height: 360), HistoryView(
                entries: entries, hasMore: false, onSearch: { _ in }, onLoadMore: {}, onInsert: { _ in }, onClear: {}, onClose: {}
            ))
        }
    }
}
