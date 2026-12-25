import Foundation
import GRDB

/// Whether a stored plan was measured while the statement ran or is the
/// planner's forecast. The raw values are stored, so they must not change;
/// `PlanKind` of the plan requests is a type of its own for that reason.
public enum ReplayPlanKind: String, Codable, Sendable {
    case actual
    case estimated
}

/// A user-saved execution snapshot of one query, for comparing runs over time
/// e.g. "420ms yesterday, 63ms today,
/// what changed?" (plan-wise, not just wall-clock). Distinct from
/// `query_history` (which logs every run automatically): a replay
/// snapshot only exists when the user explicitly asks to keep one.
public struct QueryReplaySnapshotRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord, Identifiable {
    public var id: UUID
    public var profileID: UUID
    /// Groups snapshots of the same query across time — see `QueryReplayRecord.hash(of:)`.
    public var queryHash: String
    public var sql: String
    public var ts: Date
    public var durationMS: Double
    /// The plan as JSON, in the shape of `PlanNode.jsonString(of:)`: a tree
    /// where the engine's answer reads as one, otherwise one node per row or
    /// line of it, and one node with the whole XML document for SQL Server.
    /// Nil when the save got no plan.
    public var planJSON: String?
    /// Which kind of plan `planJSON` is, set whenever a save stores one. Nil
    /// beside a plan is a snapshot from before the kind was recorded: a
    /// measured plan on PostgreSQL and MySQL, a forecast on SQLite and
    /// libSQL. The snapshot does not name its engine, so the kind stays
    /// unknown.
    public var planKind: ReplayPlanKind?
    /// The database of the run, nil when it had none.
    public var databaseName: String?
    /// Whether it was known at the time what database the run had. Nil in a
    /// snapshot of an earlier version, which did not record it.
    public var isDatabaseKnown: Bool?

    public static let databaseTableName = "query_replay"

    public init(
        id: UUID = UUID(), profileID: UUID, queryHash: String, sql: String, ts: Date,
        durationMS: Double, planJSON: String? = nil,
        planKind: ReplayPlanKind? = nil, databaseName: String? = nil, isDatabaseKnown: Bool? = nil
    ) {
        self.id = id
        self.profileID = profileID
        self.queryHash = queryHash
        self.sql = sql
        self.ts = ts
        self.durationMS = durationMS
        self.planJSON = planJSON
        self.planKind = planKind
        self.databaseName = databaseName
        self.isDatabaseKnown = isDatabaseKnown
    }
}

public enum QueryReplayRecord {
    /// Deterministic content hash so re-running the same query (modulo
    /// whitespace) groups under one `queryHash` — no crypto dependency, FNV-1a
    /// (keeps the module Linux-clean).
    public static func hash(of sql: String) -> String {
        let normalized = sql
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0 == " " || $0 == "\t" || $0.isNewline })
            .joined(separator: " ")
            .lowercased()
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in normalized.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(format: "%016llx", hash)
    }
}
