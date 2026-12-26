import Foundation
import GRDB
import Testing
@testable import BerryStore

@Suite("Query Replay")
struct QueryReplayTests {
    private func makeStore() throws -> BerryStore {
        try BerryStore(path: ":memory:")
    }

    @Test func hashIsStableAcrossWhitespaceAndCase() {
        let a = QueryReplayRecord.hash(of: "SELECT * FROM orders WHERE id = 1")
        let b = QueryReplayRecord.hash(of: "  select   *  from orders\nwhere id = 1  ")
        #expect(a == b)
    }

    @Test func hashDiffersForDifferentQueries() {
        let a = QueryReplayRecord.hash(of: "SELECT * FROM orders")
        let b = QueryReplayRecord.hash(of: "SELECT * FROM customers")
        #expect(a != b)
    }

    @Test func savesAndFetchesSnapshotsNewestFirst() throws {
        let store = try makeStore()
        let profileID = UUID()
        let hash = QueryReplayRecord.hash(of: "SELECT * FROM orders")
        let older = QueryReplaySnapshotRecord(
            profileID: profileID, queryHash: hash, sql: "SELECT * FROM orders",
            ts: Date(timeIntervalSince1970: 1000), durationMS: 420
        )
        let newer = QueryReplaySnapshotRecord(
            profileID: profileID, queryHash: hash, sql: "SELECT * FROM orders",
            ts: Date(timeIntervalSince1970: 2000), durationMS: 63
        )
        try store.saveQueryReplaySnapshot(older)
        try store.saveQueryReplaySnapshot(newer)

        let snapshots = try store.queryReplaySnapshots(profileID: profileID, queryHash: hash)
        #expect(snapshots.count == 2)
        #expect(snapshots[0].durationMS == 63)
        #expect(snapshots[1].durationMS == 420)
    }

    @Test func isolatesSnapshotsByProfileAndQueryHash() throws {
        let store = try makeStore()
        let profileID1 = UUID()
        let profileID2 = UUID()
        let hashOrders = QueryReplayRecord.hash(of: "SELECT * FROM orders")
        let hashCustomers = QueryReplayRecord.hash(of: "SELECT * FROM customers")

        try store.saveQueryReplaySnapshot(QueryReplaySnapshotRecord(
            profileID: profileID1, queryHash: hashOrders, sql: "SELECT * FROM orders", ts: Date(), durationMS: 100
        ))
        try store.saveQueryReplaySnapshot(QueryReplaySnapshotRecord(
            profileID: profileID1, queryHash: hashCustomers, sql: "SELECT * FROM customers", ts: Date(), durationMS: 200
        ))
        try store.saveQueryReplaySnapshot(QueryReplaySnapshotRecord(
            profileID: profileID2, queryHash: hashOrders, sql: "SELECT * FROM orders", ts: Date(), durationMS: 300
        ))

        #expect(try store.queryReplaySnapshots(profileID: profileID1, queryHash: hashOrders).count == 1)
        #expect(try store.queryReplaySnapshots(profileID: profileID1, queryHash: hashCustomers).count == 1)
        #expect(try store.queryReplaySnapshots(profileID: profileID2, queryHash: hashOrders).count == 1)
    }

    @Test(arguments: [ReplayPlanKind.actual, .estimated, nil])
    func replaySnapshotStoresPlanKind(kind: ReplayPlanKind?) throws {
        let store = try makeStore()
        let snapshot = QueryReplaySnapshotRecord(
            profileID: UUID(), queryHash: "hash", sql: "SELECT 1", ts: Date(timeIntervalSince1970: 1000),
            durationMS: 1, planJSON: kind == nil ? nil : "[]", planKind: kind
        )

        try store.saveQueryReplaySnapshot(snapshot)

        #expect(try store.queryReplaySnapshots(profileID: snapshot.profileID, queryHash: "hash") == [snapshot])
    }

    @Test func savedPlansAreListedNotedAndDeleted() throws {
        let store = try makeStore()
        let profileID = UUID()
        func save(_ hash: String, at second: Double, plan: String?, isPlanOnly: Bool = false) throws -> UUID {
            let record = QueryReplaySnapshotRecord(
                profileID: profileID, queryHash: hash, sql: "SELECT 1", ts: Date(timeIntervalSince1970: second),
                durationMS: 5, planKind: .actual, keptPlan: plan, note: "first", isPlanOnly: isPlanOnly
            )
            try store.saveQueryReplaySnapshot(record)
            #expect(try store.queryReplaySnapshots(profileID: profileID, queryHash: hash).contains(record))
            return record.id
        }
        let older = try save("a", at: 1, plan: "one"), newer = try save("a", at: 2, plan: "two", isPlanOnly: true)
        let other = try save("b", at: 3, plan: "three")
        _ = try save("a", at: 4, plan: nil)

        #expect(try store.savedPlans().map(\.id) == [other, newer, older])
        let ofQuery = try store.savedPlans(of: (profileID, "a"))
        #expect(ofQuery.map(\.id) == [newer, older] && ofQuery.map(\.isPlanOnly) == [true, false])
        #expect(try store.savedPlans(of: (UUID(), "a")).isEmpty)
        #expect(try store.keptPlan(id: older) == "one")

        try store.setNote("after the index", ofQueryReplay: older)
        try store.deleteQueryReplaySnapshots(ids: [newer, other])
        #expect(try store.savedPlans().map(\.note) == ["after the index"])
        #expect(try store.keptPlan(id: newer) == nil)
    }

    /// The texts in the store, which a renamed case must not change.
    @Test func planKindsHaveFixedNames() {
        #expect(ReplayPlanKind(rawValue: "actual") == .actual)
        #expect(ReplayPlanKind(rawValue: "estimated") == .estimated)
    }

    /// A snapshot from before the kind was recorded keeps its plan, and the
    /// kind is not guessed.
    @Test func migrationLeavesOldPlanKindNull() throws {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try SQLiteVecExtension.install(into: db) }
        let queue = try DatabaseQueue(path: ":memory:", configuration: configuration)
        try BerryStore.migrator.migrate(queue, upTo: "v41-mongo-sign-in")
        let plan = #"[{"id":1,"text":"Seq Scan on t (actual time=0.01..0.02)","children":[]}]"#
        try queue.write { db in
            let rows: [(sql: String, json: String?)] = [("SELECT 1", plan), ("SELECT 2", nil)]
            for (sql, json) in rows {
                try db.execute(
                    sql: """
                        INSERT INTO query_replay (id, profileID, queryHash, sql, ts, durationMS, planJSON)
                        VALUES (?, ?, 'hash', ?, ?, 1.5, ?)
                        """,
                    arguments: [UUID(), UUID(), sql, Date(timeIntervalSince1970: 1000), json]
                )
            }
        }

        try BerryStore.migrator.migrate(queue)

        let snapshots = try queue.read { try QueryReplaySnapshotRecord.order(Column("sql")).fetchAll($0) }
        #expect(snapshots.map(\.planJSON) == [plan, nil])
        #expect(snapshots.map(\.planKind) == [nil, nil])
        #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT count(planKind) FROM query_replay") } == 0)
    }
}
