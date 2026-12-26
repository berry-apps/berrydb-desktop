import BerryDriverKit
import Foundation

/// What the last save of a grid changed: the rows it touched, with their
/// values before and after it. Kept in memory, so that it can be taken back.
public struct LastSave: Sendable {
    public struct Cell: Equatable, Sendable {
        public let column: String
        /// Nil for a row that the save added.
        public let earlier: BerryValue?
        /// Nil for a row that the save deleted.
        public let saved: BerryValue?
    }

    public enum Kind: Hashable, Sendable {
        case changed, added, deleted
    }

    public struct Row: Sendable {
        public let kind: Kind
        /// Where the row is after the save, and for a deleted one where it
        /// was. Nil when the server made the key and did not say which.
        public let key: ChangeSet.RowKey?
        /// The edited cells of a changed row, and all of any other.
        public var cells: [Cell]
        /// Why the save cannot be taken back for this row.
        public var obstacle: Obstacle?
    }

    public enum Obstacle: Equatable, Sendable {
        /// These cells were changed after the save.
        case changedSince([CurrentCell])
        /// The row was deleted after the save.
        case gone
        /// Another row has the key of the deleted one.
        case keyTaken
        /// The save deleted or changed rows of these tables as well.
        case changedOtherTables([String])
        /// These triggers ran when the row was deleted.
        case ranTriggers([String])
        /// Rows of these tables refer to the added row.
        case isReferenced([String])
        /// The rows of these tables that the row referred to are gone.
        case refersToNothing([String])
        /// These tables could not be read, so it is not known whether they hold
        /// rows that refer to it, or the one it refers to.
        case relatedNotRead([String])
        /// Other tables inherit from this one. The row can be of one of them,
        /// with columns that were not read, or share its key with one there.
        case isInherited
        /// These tables refer to a partition or an inheriting table and not to
        /// the table itself, and their rows change with the row.
        case isReferencedBelow([String])
        /// The key was changed, which can move the row to another partition.
        case changesPartition
        /// What the save did in other tables could not be found out.
        case effectsUnknown
        /// As `effectsUnknown`, for want of this permission.
        case permissionMissing(String)
        /// No statement can write the earlier values of these columns.
        case unwritable([String])
        /// The saved values of these columns can read the same as others.
        case indistinct([String])
        /// The save touched more than is kept.
        case tooLarge
        /// The row could not be read while it was saved.
        case notRead
        /// The server made the key of the added row and did not say which.
        case keyUnknown
        /// The row was added or deleted on an engine without transactions,
        /// where only the statement itself can compare it, and none can say
        /// that an item has no other attribute
        /// (https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Expressions.OperatorsAndFunctions.html).
        /// Deleting an added item could take what others gave it, and a
        /// deleted one can have held more than was read before.
        case notComparable
        /// An undo that fails halfway would leave its first statements in the
        /// table, and a check after it could not take them back.
        case ignoresRollback
        /// The row holds what it did before the save, as when a trigger put
        /// that back.
        case unchanged
    }

    public struct CurrentCell: Equatable, Sendable {
        public let column: String
        public let earlier: BerryValue?
        public let saved: BerryValue
        /// Nil when the row has no such column any more.
        public let current: BerryValue?
    }

    /// Of the values, in bytes.
    static let largestSize = 8 * 1024 * 1024
    /// Each change can cost one more round trip to the server.
    static let mostChanges = 500

    /// The table and its key, without a change.
    let table: ChangeSet
    /// As they were when it was saved.
    let facts: UndoFacts?
    /// In the order they were saved in.
    public internal(set) var rows: [Row]
    /// Of the session, see `SavedRowReader.timeZone`.
    var timeZone: String?
}

/// Watches a save from inside its transaction, where the engine has one.
protocol SaveObserver: Sendable {
    /// Before the first statement. `approval` is that of the save.
    func willSave(_ changes: ChangeSet, on session: Session, approval: WriteAuthorization) async throws
    /// After the statement at `index`. Not called without a transaction.
    func didRun(_ index: Int) async throws
    /// Before the commit. Not called without a transaction.
    func willCommit(_ changes: ChangeSet, on session: Session) async throws
}

/// Keeps what a save changes. A read that fails keeps less and does not stop
/// the save.
public actor SaveRecorder: SaveObserver {
    private let facts: UndoFacts?
    private var changes: ChangeSet?
    private var session: Session?
    /// By the position of the change, as everything below.
    private var before: [Int: SavedRowReader.Row]?
    private var after: [Int: SavedRowReader.Row]?
    private var followers: [Int: [String]]?
    private var keys: [Int: ChangeSet.RowKey] = [:]
    private var serverNamedAKey = false
    private var timeZone: String?
    private var isTooLarge = false

    public init(facts: UndoFacts?) { self.facts = facts }

    func willSave(_ changes: ChangeSet, on session: Session, approval: WriteAuthorization) async throws {
        self.changes = changes
        self.session = session
        isTooLarge = changes.count > LastSave.mostChanges || changes.payloadBytes > LastSave.largestSize
        guard !isTooLarge else { return }
        var edited: [Int] = [], deleted: [Int] = [], columns = changes.pkColumns, changesKey = false
        for (index, change) in changes.changes.enumerated() {
            switch change {
            case .insert: break
            case .delete: if session.supportsTransactions { deleted.append(index) }
            case .update(_, let cells):
                edited.append(index)
                for cell in cells {
                    if changes.isKey(cell.column) { changesKey = true } else if !columns.contains(cell.column) { columns.append(cell.column) }
                }
            }
        }
        let zone = try await attempt { try await SavedRowReader.timeZone(for: changes, on: session) }
        timeZone = zone ?? nil
        // An item of DynamoDB says by its columns which it has.
        let read = session.supportsTransactions ? columns : nil
        let edits = SavedRowReader.Lock(approval: approval, coversKey: changesKey)
        guard let changed = try await earlierRows(edited, columns: read, lock: edits),
              let gone = try await earlierRows(deleted, columns: facts?.columns, lock: SavedRowReader.Lock(approval: approval))
        else { return }
        before = changed.merging(gone) { row, _ in row }
        guard let facts else { return }
        // The DELETE looks for these rows as well and locks them.
        followers = try await attempt { try await facts.referring(to: gone, thatFollow: true, on: session, approval: approval).tables }
    }

    /// The rows of the changes at `positions`, by position. Nil when a read
    /// failed, or when they are more than is kept: the rest is then not read.
    private func earlierRows(
        _ positions: [Int], columns: [String]?, lock: SavedRowReader.Lock
    ) async throws -> [Int: SavedRowReader.Row]? {
        guard let changes, let session else { return nil }
        var rows: [Int: SavedRowReader.Row] = [:], size = 0
        for start in stride(from: 0, to: positions.count, by: SavedRowReader.keysPerStatement) {
            let chunk = Array(positions[start..<min(start + SavedRowReader.keysPerStatement, positions.count)])
            let keys = chunk.compactMap { changes.changes[$0].key }
            let read = try await attempt {
                try await SavedRowReader.rows(withKeys: keys, of: changes, on: session, columns: columns, lock: lock)
            }
            guard let read else { return nil }
            for (index, row) in read {
                rows[chunk[index]] = row
                size += row.values.payloadBytes
            }
            guard size <= LastSave.largestSize else {
                isTooLarge = true
                return nil
            }
        }
        return rows
    }

    func didRun(_ index: Int) async throws {
        guard !isTooLarge, let changes, let session, case .insert(let values) = changes.changes[index] else { return }
        if let key = SavedRowReader.key(ofInserted: values, in: changes, driver: session.config.driver) {
            keys[index] = key
            return
        }
        let hasAnswered = serverNamedAKey
        let made = try await attempt {
            try await SavedRowReader.generatedKey(ofInserted: values, in: changes, on: session, hasAnswered: hasAnswered)
        }
        guard let key = made ?? nil else { return }
        serverNamedAKey = true
        // A server that made no key for this row can still name the last one.
        if !keys.values.contains(key) { keys[index] = key }
    }

    func willCommit(_ changes: ChangeSet, on session: Session) async throws {
        guard !isTooLarge else { return }
        for (index, change) in changes.changes.enumerated() {
            guard case .update(let key, let cells) = change else { continue }
            keys[index] = changes.key(key, after: cells)
        }
        let wanted = keys.sorted { $0.key < $1.key }
        let columns = facts?.columns
        let read = try await attempt {
            try await SavedRowReader.rows(withKeys: wanted.map(\.value), of: changes, on: session, columns: columns)
        }
        guard let read else { return }
        after = Dictionary(uniqueKeysWithValues: read.map { (wanted[$0.key].key, $0.value) })
    }

    /// Nil when the read failed. One that ended the transaction, or was given
    /// up by the user, ends the save as well: the statements after it would
    /// run without the ones before.
    private func attempt<Value: Sendable>(_ read: @Sendable () async throws -> Value) async throws -> Value? {
        do {
            return try await read()
        } catch {
            if error.endsTheReads { throw error }
            guard let session, session.supportsTransactions else { return nil }
            // A deadlock, for one, undoes the whole transaction.
            var options = TransactionScope.Options(recordHistory: false)
            options.joinsOnly = true
            let isOpen = try? await TransactionScope.run(on: session, options: options) { runner -> (Bool, TransactionScope.End) in
                (await runner.isAtomic, .commit)
            }.value
            guard isOpen == true else { throw error }
            return nil
        }
    }

    /// The rows as the save left them, by the position of their change, which
    /// spares the grid a read. Nil when they were not read, and when a trigger
    /// can change them once more at the commit.
    public var savedRows: [Int: SavedRowReader.Row]? { facts?.triggers.isEmpty == true ? after : nil }

    /// The first `count` changes, which were saved. Nil when they changed
    /// nothing.
    public func lastSave(first count: Int) -> LastSave? {
        guard let changes, let session else { return nil }
        var rows: [LastSave.Row] = []
        for (index, change) in changes.changes.prefix(count).enumerated() {
            if isTooLarge {
                rows.append(LastSave.Row(kind: change.kind, key: change.key, cells: [], obstacle: .tooLarge))
                continue
            }
            switch change {
            case .update(let key, let cells): rows.append(changed(index, key, cells, in: changes, on: session))
            case .insert(let values): rows.append(added(index, values, in: changes, on: session))
            case .delete(let key):
                // Another client had deleted it, unless a policy lets the
                // account delete the row and not lock it.
                if session.supportsTransactions, facts?.hidesRows != true, let before, before[index] == nil { continue }
                rows.append(deleted(index, key, in: changes, on: session))
            }
        }
        guard !rows.isEmpty else { return nil }
        var size = 0
        for index in rows.indices {
            for cell in rows[index].cells { size += [cell.earlier, cell.saved].compactMap(\.self).payloadBytes }
            guard size > LastSave.largestSize else { continue }
            rows[index].cells = []
            if rows[index].obstacle == nil { rows[index].obstacle = .tooLarge }
        }
        return LastSave(table: changes.emptied, facts: facts, rows: rows, timeZone: timeZone)
    }

    private func changed(
        _ index: Int, _ key: ChangeSet.RowKey, _ cells: [ChangeSet.Cell], in changes: ChangeSet, on session: Session
    ) -> LastSave.Row {
        let newKey = changes.key(key, after: cells)
        var row = LastSave.Row(kind: .changed, key: newKey, cells: [])
        guard let earlier = before?[index] else {
            row.obstacle = .notRead
            return row
        }
        for cell in cells {
            // An engine without transactions stores what it is sent, and a
            // read right after the write can still return the row before it.
            let saved = session.supportsTransactions ? after?[index]?.value(of: cell.column) : cell.value
            guard let saved else {
                row.obstacle = .notRead
                return row
            }
            // DynamoDB can answer with an older version of the item, and the
            // save does not compare it there.
            let value = earlier.value(of: cell.column)
            if !session.supportsTransactions, let original = cell.original, !original.isIdentical(to: value) {
                row.obstacle = .notRead
                return row
            }
            row.cells.append(LastSave.Cell(column: cell.column, earlier: value, saved: saved))
        }
        if let after = after?[index] { row = LastSave.Row(kind: .changed, key: changes.key(of: after) ?? newKey, cells: row.cells) }
        guard let facts else {
            row.obstacle = .effectsUnknown
            return row
        }
        row.obstacle = facts.obstacle(toChanging: cells.map(\.column), key: changes.pkColumns)
            ?? unwritable(row.cells, in: changes, on: session) ?? indistinct(row.cells, in: changes, on: session)
        return row
    }

    private func added(
        _ index: Int, _ values: ChangeSet.RowKey, in changes: ChangeSet, on session: Session
    ) -> LastSave.Row {
        guard session.supportsTransactions else {
            let key = SavedRowReader.key(ofInserted: values, in: changes, driver: session.config.driver)
            return LastSave.Row(kind: .added, key: key, cells: [], obstacle: .notComparable)
        }
        guard let key = keys[index] else { return LastSave.Row(kind: .added, key: nil, cells: [], obstacle: .keyUnknown) }
        guard let row = after?[index] else { return LastSave.Row(kind: .added, key: key, cells: [], obstacle: .notRead) }
        let isMade = SavedRowReader.key(ofInserted: values, in: changes, driver: session.config.driver) == nil
        // The key the server named last can be of another row.
        if isMade, !RowCheck.holds(values.map { (column: $0.key, value: $0.value) }, in: row) {
            return LastSave.Row(kind: .added, key: nil, cells: [], obstacle: .keyUnknown)
        }
        let cells = zip(row.columns, row.values).map { LastSave.Cell(column: $0, earlier: nil, saved: $1) }
        return LastSave.Row(kind: .added, key: changes.key(of: row) ?? key, cells: cells, obstacle: indistinct(cells, in: changes, on: session))
    }

    private func deleted(_ index: Int, _ key: ChangeSet.RowKey, in changes: ChangeSet, on session: Session) -> LastSave.Row {
        var row = LastSave.Row(kind: .deleted, key: key, cells: [])
        guard session.supportsTransactions else {
            row.obstacle = .notComparable
            return row
        }
        guard let earlier = before?[index] else {
            row.obstacle = .notRead
            return row
        }
        row.cells = zip(earlier.columns, earlier.values).map { LastSave.Cell(column: $0, earlier: $1, saved: nil) }
        if let obstacle = facts?.obstacleToDeleting {
            row.obstacle = obstacle
            return row
        }
        guard let facts, let followers else {
            row.obstacle = .effectsUnknown
            return row
        }
        let triggers = facts.triggers(on: [.delete])
        if !triggers.isEmpty {
            row.obstacle = .ranTriggers(triggers)
        } else if let names = followers[index] {
            row.obstacle = .changedOtherTables(names)
        } else {
            let written = row.cells.filter { !facts.rules.generatedColumns.contains($0.column) }
            row.obstacle = unwritable(written, in: changes, on: session)
        }
        return row
    }

    private func unwritable(_ cells: [LastSave.Cell], in changes: ChangeSet, on session: Session) -> LastSave.Obstacle? {
        let columns = cells.filter { cell in
            isReadInexactly(cell.column, in: changes) || cell.earlier.map(session.canPutBack) != true
        }.map(\.column)
        return columns.isEmpty ? nil : .unwritable(columns)
    }

    private func indistinct(_ cells: [LastSave.Cell], in changes: ChangeSet, on session: Session) -> LastSave.Obstacle? {
        let columns = cells.filter { cell in
            isReadInexactly(cell.column, in: changes) || cell.saved.map(session.canCompare) != true
        }.map(\.column)
        return columns.isEmpty ? nil : .indistinct(columns)
    }

    /// A `sql_variant` of SQL Server keeps the type of each value, which the
    /// value as it is read does not say
    /// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/sql-variant-transact-sql).
    private func isReadInexactly(_ column: String, in changes: ChangeSet) -> Bool {
        let isMasked = facts?.limits.maskedColumns.contains { $0.caseInsensitiveCompare(column) == .orderedSame } == true
        return isMasked || changes.catalogType(of: column)?.lowercased() == "sql_variant"
    }
}

extension Session {
    /// Only PostgreSQL reads the literals of the infinities and of NaN as
    /// numbers.
    fileprivate func canPutBack(_ value: BerryValue) -> Bool {
        if case .double(let number) = value, !number.isFinite, config.driver != .postgres { return false }
        return ReadValueExactness.canBeWrittenBack(value) && canCompare(value)
    }

    /// Without a transaction the statement itself has to compare the row with
    /// what was saved, so that value has to be written too. A dialect that
    /// compares with a value also stores it as it was read, which DynamoDB's
    /// does not with a list or a map.
    fileprivate func canCompare(_ value: BerryValue) -> Bool {
        guard supportsTransactions else { return dialect.nullSafeEquals("c", value, catalogType: nil) != nil }
        return ReadValueExactness.isReadExactly(value)
    }
}

extension ChangeSet.Change {
    fileprivate var kind: LastSave.Kind {
        switch self {
        case .update: .changed
        case .insert: .added
        case .delete: .deleted
        }
    }
}

extension ChangeSet {
    fileprivate var payloadBytes: Int {
        var bytes = 0
        for change in changes {
            switch change {
            case .update(_, let cells): bytes += cells.map(\.value).payloadBytes
            case .insert(let values): bytes += Array(values.values).payloadBytes
            case .delete: break
            }
        }
        return bytes
    }

    /// As the server returns it: a `7` typed into a text column is a text.
    fileprivate func key(of row: SavedRowReader.Row) -> RowKey? {
        var key: RowKey = [:]
        for column in pkColumns { key[column] = row.value(of: column) }
        return key.count == pkColumns.count ? key : nil
    }
}
