import BerryDriverKit
import Foundation

/// A staged edit whose statement did not change exactly its one row. The
/// whole save was rolled back.
public struct RowConflictError: LocalizedError, Sendable {
    public enum Reason: Equatable, Sendable {
        /// Edited columns hold other values than when the row was read.
        case changed([ChangedCell])
        /// The server says that one of these columns no longer holds what was
        /// read, and what it returns for them looks the same.
        case indistinguishable(columns: [String])
        /// No row has the key any more.
        case missing
        /// The key finds this many rows.
        case keyNotUnique(rows: Int)
        /// The row is as it was read, and the server did not change it, as
        /// when a trigger skips the statement.
        case notUpdated
        /// The row to delete is still there.
        case notDeleted
        /// The server did not add the new row.
        case notInserted
        /// The undo of a save did not give these columns their earlier values,
        /// as when a trigger stores others.
        case notRestored(columns: [String])
        /// Rows of these tables refer to the row that an undo would delete.
        case isReferenced(tables: [String])
        /// The table has other foreign keys, triggers or columns than when the
        /// undo was reviewed, or the session another time zone, or that could
        /// not be found out.
        case setupChanged
    }

    public struct ChangedCell: Equatable, Sendable {
        public let column: String
        public let read: BerryValue
        public let current: BerryValue
    }

    public let table: TableRef
    /// The key the row was read with, or the one a new row was sent with; nil
    /// for a new row whose key the server fills in.
    public let key: ChangeSet.RowKey?
    public let reason: Reason
    /// The row as the server has it now, for `changed` and
    /// `indistinguishable`.
    public let current: SavedRowReader.Row?

    init(table: TableRef, key: ChangeSet.RowKey?, reason: Reason, current: SavedRowReader.Row? = nil) {
        self.table = table
        self.key = key
        self.reason = reason
        self.current = current
    }

    /// `id = 5, region = eu`; nil without a key.
    public var rowName: String? { Self.name(of: key) }

    public static func name(of key: ChangeSet.RowKey?) -> String? {
        guard let key, !key.isEmpty else { return nil }
        return key.keys.sorted().map { "\($0) = \(shown(key[$0] ?? .null))" }.joined(separator: ", ")
    }

    /// Characters of a value shown in a message.
    private static let shownLength = 60

    public static func shown(_ value: BerryValue) -> String {
        let text = value.displayString ?? "NULL"
        return text.count > shownLength ? text.prefix(shownLength) + "…" : text
    }

    public var errorDescription: String? {
        let row = "The row \(rowName.map { "with \($0) " } ?? "")in \(table.name)"
        let what = switch reason {
        case .changed(let cells): "has changed since it was read (\(cells.map(\.column).joined(separator: ", ")))"
        case .indistinguishable(let columns): "could not be compared with what was read (\(columns.joined(separator: ", ")))"
        case .missing: "was deleted since it was read, or its key changed"
        case .keyNotUnique(let rows): "is not the only one with that key: \(rows) rows match"
        case .notUpdated: "was not changed by the server"
        case .notDeleted: "was not deleted by the server"
        case .notInserted: "was not added by the server"
        case .notRestored(let columns): "did not get its earlier values back (\(columns.joined(separator: ", ")))"
        case .isReferenced(let tables): "is referred to by rows in \(tables.joined(separator: ", "))"
        case .setupChanged: "was reviewed with other foreign keys, triggers or columns of the table, or in another time zone"
        }
        return "\(row) \(what). Nothing was saved."
    }
}
