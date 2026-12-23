import BerryStore
import Foundation

/// Compares two saved Query Replay snapshots of the same query
/// — "420ms yesterday, 63ms today, −85%" — and tells whether their plans
/// can be compared. Pure: the caller supplies the snapshots
/// (`BerryStore.queryReplaySnapshots`).
public enum QueryReplayComparator {
    public struct Comparison: Sendable, Equatable {
        public let earlier: QueryReplaySnapshotRecord
        public let later: QueryReplaySnapshotRecord
        public let deltaMS: Double
        /// Positive = later run was slower; negative = faster. `nil` when
        /// `earlier` took 0ms (can't express a meaningful percentage).
        public let percentChange: Double?
        public let plans: PlanComparability

        public var improved: Bool { deltaMS < 0 }
    }

    /// Whether the plans of two snapshots can be held against each other. A
    /// measured plan has times and row counts of a run and a forecast has
    /// not, so a difference between the two would say nothing about the
    /// query.
    public enum PlanComparability: Sendable, Equatable {
        /// Both snapshots have a plan of this kind.
        case comparable(ReplayPlanKind)
        /// Both have a plan, of different kinds or of a kind that was not
        /// recorded.
        case notComparable
        /// At least one snapshot has no plan.
        case missing
    }

    /// Compares the two most recent snapshots (already ordered newest-first,
    /// as `BerryStore.queryReplaySnapshots` returns them). `nil` when fewer
    /// than 2 snapshots exist — nothing to compare yet.
    public static func compareLatestTwo(_ snapshots: [QueryReplaySnapshotRecord]) -> Comparison? {
        guard snapshots.count >= 2 else { return nil }
        return compare(earlier: snapshots[1], later: snapshots[0])
    }

    public static func compare(earlier: QueryReplaySnapshotRecord, later: QueryReplaySnapshotRecord) -> Comparison {
        let delta = later.durationMS - earlier.durationMS
        let percent = earlier.durationMS == 0 ? nil : (delta / earlier.durationMS) * 100
        return Comparison(
            earlier: earlier, later: later, deltaMS: delta, percentChange: percent,
            plans: planComparability(of: earlier, and: later)
        )
    }

    private static func planComparability(
        of earlier: QueryReplaySnapshotRecord, and later: QueryReplaySnapshotRecord
    ) -> PlanComparability {
        guard earlier.planJSON != nil, later.planJSON != nil else { return .missing }
        guard let kind = earlier.planKind, kind == later.planKind else { return .notComparable }
        return .comparable(kind)
    }
}
