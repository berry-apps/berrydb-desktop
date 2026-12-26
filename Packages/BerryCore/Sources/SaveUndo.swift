import BerryDriverKit
import Foundation

/// The statements that take a save back, made from the rows as they are now.
public struct SaveUndo: Sendable {
    /// The last change of the save comes first, so that a key is free again
    /// before the row that had it returns.
    public let changes: ChangeSet
    /// What stays as it is, and why.
    public let leftOut: [LastSave.Row]
    /// The triggers that ran with the save. What they did in other rows stays.
    public let ranTriggers: [String]
    /// Those that run with `changes`.
    public let runsTriggers: [String]
    /// Whether the account may not see all triggers and foreign keys.
    public var mayMissEffects: Bool { facts.limits.mayOmitEffects }
    /// The columns that the server set with an edit of the save and sets again
    /// with its undo. Their earlier values were not read, as those of any other
    /// column that was not edited.
    public var columnsNotPutBack: [String] {
        let edits = rows.filter { $0.kind == .changed }
        return facts.limits.columnsSetOnUpdate.filter { column in
            edits.contains { row in !row.cells.contains { $0.column.caseInsensitiveCompare(column) == .orderedSame } }
        }
    }
    /// The rows of `changes`, in the same order.
    let rows: [LastSave.Row]
    /// Where they are in the save.
    var positions: [Int] = []
    /// As they are now.
    let facts: UndoFacts
    var timeZone: String?
}

extension LastSave {
    /// Reads the rows and changes nothing. `facts` are those of the table as
    /// it is now: a foreign key or a trigger can have come since the save.
    public func undo(on session: Session, facts now: UndoFacts?) async throws -> SaveUndo {
        let session = session.requiring(database: table.table.catalog)
        var rows = rows
        guard let now, now.missingPermission == nil else {
            let obstacle: Obstacle = now?.missingPermission.map(Obstacle.permissionMissing) ?? .effectsUnknown
            for index in rows.indices where rows[index].obstacle == nil { rows[index].obstacle = obstacle }
            return SaveUndo(
                changes: table, leftOut: rows, ranTriggers: [], runsTriggers: [], rows: [], facts: UndoFacts(table: table.table)
            )
        }
        for index in rows.indices where rows[index].obstacle == nil { rows[index].obstacle = Self.obstacle(to: rows[index], facts: now) }
        let zone = try await SavedRowReader.timeZone(for: table, on: session)
        if zone != timeZone { refuse(&rows) { isMoment($1, in: $0) } }
        try await findRepeatedHours(in: &rows, on: session)
        let current = try await currentRows(of: rows, columns: now.columns, on: session)
        try await findReferences(of: &rows, current: current, facts: now, on: session)

        var changes = table
        changes.insertRules = now.rules
        var undone: [Row] = [], positions: [Int] = [], leftOut: [Row] = []
        var freed: Set<ChangeSet.RowKey> = []
        for index in rows.indices.reversed() {
            var row = rows[index]
            if row.obstacle == nil { row.obstacle = obstacle(to: row, current: current[index], freed: freed) }
            guard row.obstacle == nil, let key = row.key else {
                leftOut.append(row)
                continue
            }
            if row.kind != .deleted { freed.insert(key) }
            if stage(row, at: key, in: &changes) {
                undone.append(row)
                positions.append(index)
            } else {
                row.obstacle = .unchanged
                leftOut.append(row)
            }
        }
        let kinds = Set(undone.map(\.kind))
        return SaveUndo(
            changes: changes, leftOut: leftOut.reversed(), ranTriggers: facts?.triggers(on: Set(kinds.map(\.event))) ?? [],
            runsTriggers: now.triggers(on: Set(kinds.map(\.undoingEvent))), rows: undone,
            positions: positions, facts: now, timeZone: zone
        )
    }

    /// What the table as it is now says against taking `row` back.
    private static func obstacle(to row: Row, facts now: UndoFacts) -> Obstacle? {
        guard now.limits.followsRollback else { return .ignoresRollback }
        switch row.kind {
        case .changed: return nil
        case .added: return now.obstacleToDeleting
        case .deleted:
            // One that is newer than the row was not read with it.
            let missing = now.columns(missingIn: row.cells.map(\.column))
            return missing.isEmpty ? nil : .unwritable(missing)
        }
    }

    /// By the position of the row.
    private func currentRows(of rows: [Row], columns: [String]?, on session: Session) async throws -> [Int: SavedRowReader.Row] {
        let known = rows.indices.filter { rows[$0].obstacle == nil && rows[$0].key != nil }
        let read = try await SavedRowReader.rows(withKeys: known.compactMap { rows[$0].key }, of: table, on: session, columns: columns)
        return Dictionary(uniqueKeysWithValues: read.map { (known[$0.key], $0.value) })
    }

    /// The server would refuse to delete a row that others refer to, or
    /// delete those as well, and to put back one that refers to nothing.
    private func findReferences(
        of rows: inout [Row], current: [Int: SavedRowReader.Row], facts: UndoFacts, on session: Session
    ) async throws {
        var added: [Int: SavedRowReader.Row] = [:], returning: [Int: SavedRowReader.Row] = [:]
        for index in rows.indices where rows[index].obstacle == nil {
            let cells = rows[index].cells
            let earlier = SavedRowReader.Row(columns: cells.map(\.column), values: cells.map { $0.earlier ?? .null })
            switch rows[index].kind {
            case .added: added[index] = current[index]
            case .deleted: returning[index] = earlier
            case .changed:
                returning[index] = earlier
                // Of a foreign key that is newer than the save.
                switch facts.obstacle(toChanging: earlier.columns, key: table.pkColumns) {
                case .changedOtherTables(let names): rows[index].obstacle = .isReferenced(names)
                case let other: rows[index].obstacle = other
                }
            }
        }
        let children = try await facts.referring(to: added, thatFollow: false, on: session, allowsUnread: true)
        let parents = try await facts.missing(for: returning, on: session)
        for (index, names) in children.unread { rows[index].obstacle = .relatedNotRead(names) }
        for (index, names) in parents.unread { rows[index].obstacle = .relatedNotRead(names) }
        for (index, names) in children.tables { rows[index].obstacle = .isReferenced(names) }
        for (index, names) in parents.tables { rows[index].obstacle = .refersToNothing(names) }
    }

    /// MySQL shows a TIMESTAMP in the time zone of the session, where the
    /// hour that comes twice when summer time ends reads the same both times,
    /// and is written as one of them
    /// (https://dev.mysql.com/doc/refman/8.4/en/date-and-time-functions.html#function_unix-timestamp).
    /// Clocks go back by one hour, by half of one in `Australia/Lord_Howe` and
    /// by two in `Antarctica/Troll` (https://github.com/eggert/tz).
    private func findRepeatedHours(in rows: inout [Row], on session: Session) async throws {
        guard session.config.driver == .mysql else { return }
        var moments: Set<BerryValue> = []
        for row in rows where row.obstacle == nil {
            for cell in row.cells {
                for value in [cell.earlier, cell.saved].compactMap(\.self) where isMoment(value, in: cell.column) { moments.insert(value) }
            }
            for (column, value) in row.key ?? [:] where isMoment(value, in: column) { moments.insert(value) }
        }
        // A zero date is a text.
        let asked = Array(moments.filter { if case .timestamp = $0 { true } else { false } })
        var repeated: Set<BerryValue> = []
        for start in stride(from: 0, to: asked.count, by: SavedRowReader.keysPerStatement) {
            let chunk = asked[start..<min(start + SavedRowReader.keysPerStatement, asked.count)]
            let questions = chunk.map { moment -> String in
                let time = "CAST(\(session.dialect.literal(moment)) AS DATETIME(6))"
                let others = [-7200, -3600, -1800, 1800, 3600, 7200].map { "\(time) <=> FROM_UNIXTIME(UNIX_TIMESTAMP(\(time)) + \($0))" }
                return others.joined(separator: " OR ")
            }
            let answers = try await SavedRowReader.rows(of: "SELECT " + questions.joined(separator: ", "), on: session)
            for (moment, answer) in zip(chunk, answers.first?.values ?? []) where answer != .int(0) { repeated.insert(moment) }
        }
        if !repeated.isEmpty { refuse(&rows) { isMoment($1, in: $0) && repeated.contains($1) } }
    }

    /// A driver that knows the time zone of the session says so with the
    /// value. For any other the type of the column tells.
    private func isMoment(_ value: BerryValue, in column: String) -> Bool {
        if case .timestamp(_, hasTimezone: true) = value { return true }
        return !value.isNull && table.isTimestamp(column)
    }

    /// Leaves out the rows with a value that is not certain to be the same
    /// when it is written or compared.
    private func refuse(_ rows: inout [Row], where isUncertain: (String, BerryValue) -> Bool) {
        for index in rows.indices where rows[index].obstacle == nil {
            let cells = rows[index].cells
            let earlier = cells.filter { cell in cell.earlier.map { isUncertain(cell.column, $0) } == true }.map(\.column)
            var saved = cells.filter { cell in cell.saved.map { isUncertain(cell.column, $0) } == true }.map(\.column)
            // By another moment the key finds another row.
            for (column, value) in rows[index].key ?? [:] where isUncertain(column, value) && !saved.contains(column) {
                saved.append(column)
            }
            if !earlier.isEmpty {
                rows[index].obstacle = .unwritable(earlier)
            } else if !saved.isEmpty {
                rows[index].obstacle = .indistinct(saved)
            }
        }
    }

    /// `freed` are the keys that the undo takes from their rows: the save can
    /// have given the key of a deleted row to another one.
    private func obstacle(to row: Row, current: SavedRowReader.Row?, freed: Set<ChangeSet.RowKey>) -> Obstacle? {
        if row.kind == .deleted {
            let isFree = current == nil || row.key.map(freed.contains) == true
            return isFree ? nil : .keyTaken
        }
        guard let current else { return .gone }
        let changed = row.changes(in: current)
        return changed.isEmpty ? nil : .changedSince(changed)
    }

    /// False when there is nothing to change.
    private func stage(_ row: Row, at key: ChangeSet.RowKey, in changes: inout ChangeSet) -> Bool {
        switch row.kind {
        case .changed:
            let cells = row.cells.filter { $0.earlier?.isIdentical(to: $0.saved) == false }
            for cell in cells {
                changes.stageUpdate(pk: key, column: cell.column, value: cell.earlier ?? .null, original: cell.saved)
            }
            if cells.isEmpty { return false }
            changes.expected[key] = row.cells.compactMap { cell in cell.saved.map { ChangeSet.Cell(column: cell.column, value: $0) } }
        case .added:
            changes.stageDelete(pk: key)
        case .deleted:
            let written = row.cells.filter { !changes.insertRules.generatedColumns.contains($0.column) }
            changes.stageInsert(values: Dictionary(written.map { ($0.column, $0.earlier ?? .null) }) { first, _ in first })
        }
        return true
    }
}

extension LastSave.Kind {
    fileprivate var event: TableTrigger.Event {
        switch self {
        case .changed: .update
        case .added: .insert
        case .deleted: .delete
        }
    }

    fileprivate var undoingEvent: TableTrigger.Event {
        switch self {
        case .changed: .update
        case .added: .delete
        case .deleted: .insert
        }
    }
}

extension LastSave.Row {
    /// The cells that `current` no longer has as they were saved. Of an added
    /// row, which would be deleted, also those of columns that are newer.
    fileprivate func changes(in current: SavedRowReader.Row) -> [LastSave.CurrentCell] {
        let changed: [LastSave.CurrentCell] = cells.compactMap { cell in
            let now = current.value(of: cell.column)
            guard let saved = cell.saved, !saved.isIdentical(to: now) else { return nil }
            return LastSave.CurrentCell(column: cell.column, earlier: cell.earlier, saved: saved, current: now)
        }
        guard kind == .added else { return changed }
        let known = Set(cells.map { $0.column.lowercased() })
        let newer = zip(current.columns, current.values).filter { !known.contains($0.lowercased()) && !$1.isNull }
        return changed + newer.map { LastSave.CurrentCell(column: $0, earlier: nil, saved: .null, current: $1) }
    }
}

extension BerryValue {
    /// Stricter than `==`, which takes two spellings of one character and the
    /// two zeros as equal, and a NaN as unlike itself.
    func isIdentical(to other: BerryValue?) -> Bool {
        switch (self, other) {
        case (.double(let one), .double(let two)?): one.bitPattern == two.bitPattern
        case (.text(let one), .text(let two)?), (.json(let one), .json(let two)?): one.utf8.elementsEqual(two.utf8)
        default: self == other
        }
    }
}

extension SaveUndo {
    /// What is left of `save` once the first `count` statements ran, on an
    /// engine without transactions.
    public func rest(of save: LastSave, after count: Int) -> LastSave? {
        let done = Set(positions.prefix(count))
        var rest = save
        rest.rows = save.rows.indices.filter { !done.contains($0) }.map { save.rows[$0] }
        return rest.rows.isEmpty ? nil : rest
    }

    /// As `ChangeSet.apply`, and saves nothing when a row was changed since it
    /// was read for this, or does not get its earlier values back. `now` are
    /// the facts of the table read again: a trigger or a foreign key can have
    /// come while the review was open.
    @discardableResult
    public func apply(
        on session: Session, facts now: UndoFacts?, authorization: WriteAuthorization? = nil,
        onSaved: (@Sendable (Int) async -> Void)? = nil
    ) async throws -> ChangeSet.Applied {
        guard let now, now.isSame(as: facts) else {
            throw RowConflictError(table: changes.table, key: nil, reason: .setupChanged)
        }
        do {
            return try await changes.apply(
                on: session, authorization: authorization, onSaved: onSaved, observer: UndoCheck(undo: self)
            )
        } catch {
            await endIdentityInsert(on: session)
            throw error
        }
    }

    /// An error can end the batch between the two settings, and a rollback
    /// does not change them. The session would then refuse rows without a
    /// value for the column.
    private func endIdentityInsert(on session: Session) async {
        guard let off = changes.identityInsertOff(dialect: session.dialect) else { return }
        let session = session.requiring(database: changes.table.catalog)
        _ = try? await SavedRowReader.rows(of: off, on: session)
    }
}

/// Looks at the rows in the transaction of an undo: before it, under a lock,
/// that they still hold what was saved and that nothing refers to those it
/// deletes, and after it, that they hold what they did before the save. A
/// trigger can store something else.
private struct UndoCheck: SaveObserver {
    let undo: SaveUndo

    func willSave(_ changes: ChangeSet, on session: Session, approval: WriteAuthorization) async throws {
        guard try await SavedRowReader.timeZone(for: changes, on: session) == undo.timeZone else {
            throw RowConflictError(table: changes.table, key: nil, reason: .setupChanged)
        }
        let rows = undo.rows.filter { $0.kind != .deleted }
        let coversKey = rows.contains { row in
            row.kind == .added || row.cells.contains { changes.isKey($0.column) }
        }
        let read = try await SavedRowReader.rows(
            withKeys: rows.compactMap(\.key), of: changes, on: session, columns: undo.facts.columns,
            lock: SavedRowReader.Lock(approval: approval, coversKey: coversKey)
        )
        var added: [Int: SavedRowReader.Row] = [:]
        for (index, row) in rows.enumerated() {
            guard let current = read[index] else {
                throw RowConflictError(table: changes.table, key: row.key, reason: .missing)
            }
            let changed = row.changes(in: current).map { cell in
                RowConflictError.ChangedCell(column: cell.column, read: cell.saved, current: cell.current ?? .null)
            }
            guard changed.isEmpty else {
                throw RowConflictError(table: changes.table, key: row.key, reason: .changed(changed))
            }
            if row.kind == .added { added[index] = current }
        }
        let referring = try await undo.facts.referring(to: added, thatFollow: false, on: session, approval: approval).tables
        if let first = referring.min(by: { $0.key < $1.key }) {
            throw RowConflictError(table: changes.table, key: rows[first.key].key, reason: .isReferenced(tables: first.value))
        }
    }

    func didRun(_ index: Int) async throws {}

    func willCommit(_ changes: ChangeSet, on session: Session) async throws {
        let rows = undo.rows.filter { $0.kind != .added }
        let keys = rows.map { row in
            let earlier = row.cells.map { ChangeSet.Cell(column: $0.column, value: $0.earlier ?? .null) }
            return changes.key(row.key ?? [:], after: earlier)
        }
        let read = try await SavedRowReader.rows(withKeys: keys, of: changes, on: session, columns: undo.facts.columns)
        for (index, row) in rows.enumerated() {
            let wrong = row.cells.filter { cell in
                if changes.insertRules.generatedColumns.contains(cell.column) { return false }
                return cell.earlier?.isIdentical(to: read[index]?.value(of: cell.column)) != true
            }
            guard wrong.isEmpty else {
                let reason = RowConflictError.Reason.notRestored(columns: wrong.map(\.column))
                throw RowConflictError(table: changes.table, key: keys[index], reason: reason)
            }
        }
    }
}
