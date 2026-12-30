import Foundation
import GRDB

extension BerryStore {
    /// The change that each of these versions of routines began with, by the
    /// `SchemaRoutineRecord.id`. A version of the first list has none and is
    /// left out.
    public func routineChangeIDs(ofVersions ids: [Int64]) throws -> [Int64: Int64] {
        try read { db in
            var changes: [Int64: Int64] = [:]
            let change = try db.cachedStatement(sql: "SELECT changeID FROM schema_routine WHERE id = ? AND changeID IS NOT NULL")
            for id in ids { changes[id] = try Int64.fetchOne(change, arguments: [id]) }
            return changes
        }
    }
}
