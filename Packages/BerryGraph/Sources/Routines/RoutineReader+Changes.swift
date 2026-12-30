import BerryDriverKit
import BerryStore
import Foundation

/// How the routines of a connection changed, beside `GraphReader.changes` for
/// its tables and views.
extension RoutineReader {
    /// What one change did to routines, or to `routine` alone.
    ///
    /// A change can hold thousands. Without the texts they are listed at once,
    /// and `texts(ofVersions:)` has those that are looked at.
    public func changes(
        profileID: UUID, changeID: Int64, of routine: RoutineID? = nil, withTexts: Bool = true
    ) throws -> [RoutineChange] {
        let change = try store.schemaChanges(profileID: profileID, afterID: changeID - 1, since: nil, limit: 1).first
        let isListWhole = change?.id == changeID && change?.routineListGaps == nil
        let rows = try store.routineChanges(
            profileID: profileID, changeID: changeID, of: routine.map(RoutineStorage.key), withTexts: withTexts
        )
        let read = try versions(rows.flatMap { [$0.before, $0.after].compactMap(\.self) }, withTexts: withTexts)
        let versions = Dictionary(read.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return rows.compactMap { before, after -> RoutineChange? in
            let old = before?.id.flatMap { versions[$0] }, new = after?.id.flatMap { versions[$0] }
            let kind: RoutineChange.Kind = if let after {
                after.previousID != nil ? .changed : isListWhole ? .added : .nowListed
            } else {
                isListWhole ? .removed : .noLongerListed
            }
            return old == nil && new == nil ? nil : RoutineChange(kind: kind, before: old, after: new)
        }
    }

    /// The masked texts by `RoutineVersion.id`. A version without a text is
    /// not among them; the gap of its entry says why.
    public func texts(ofVersions ids: [Int64]) throws -> [Int64: String] { try store.routineTexts(ids: ids) }

    /// The changes that touched one routine, newest first, each with the
    /// counts of what it did to it, under the same gate as
    /// `GraphReader.changeMarks(profileID:of:)`.
    public func changeMarks(profileID: UUID, of routine: RoutineID) throws -> [SchemaChangeRecord] {
        guard let checkedAt = try store.schemaGraphState(profileID: profileID)?.lastCheckedAt else { return [] }
        return try store.routineChangeMarks(profileID: profileID, of: RoutineStorage.key(routine)).filter { $0.at <= checkedAt }
    }

    /// Why another text of `routine` would make no change. Nil when it would,
    /// also at a later reading of one that could not be read just now.
    public func unrecordedText(profileID: UUID, of routine: RoutineID) throws -> RoutineGap? {
        // Another first part makes a change too.
        guard let kept = try current(profileID: profileID, of: routine), kept.gap != RoutineStorage.firstPartAlone else { return nil }
        return switch RoutineStorage.reason(kept) {
        case .locked, .notReadYet, .notKept: nil
        case let gap: gap
        }
    }

    /// Every routine that the kept history names, by name.
    public func recorded(profileID: UUID) throws -> [RoutineID] {
        try store.recordedRoutines(profileID: profileID).compactMap(RoutineStorage.id)
    }

    /// Why routines can have been missing from the list that `change` was
    /// found by. With one of these nothing tells that a routine was added or
    /// removed on the server.
    public static func listGaps(of change: SchemaChangeRecord) -> [RoutineGap] { RoutineStorage.gaps(change.routineListGaps) }
}
