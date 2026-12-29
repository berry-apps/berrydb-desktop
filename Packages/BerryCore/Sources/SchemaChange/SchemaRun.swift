import BerryDriverKit
import Foundation

/// What the statements of an alteration made of its tables, as far as they
/// ran.
///
/// Tables and columns are followed by their ids. A column that took the name
/// of a removed one would pass for it by name, and what is left of the plan
/// would then remove its values.
public struct SchemaRun: Sendable, Equatable {
    /// As they are by then, with the new ones. A table that no statement
    /// touched is as it was read.
    public private(set) var tables: [TableDesign]
    /// The tables that a statement which ran changed or made.
    public private(set) var touched: Set<UUID> = []
    public private(set) var made: Set<UUID> = []
    public private(set) var removed: Set<UUID> = []
    /// The tables of a statement that may have run or not. `tables` has them
    /// as they were before it.
    public private(set) var unknown: Set<UUID> = []

    /// What the statements did that ran for certain, in their order.
    public private(set) var changes: [SchemaChange] = []

    init(tables: [TableDesign]) { self.tables = tables }

    /// Whether nothing of the alteration is in the database, for certain.
    public var isNothing: Bool { touched.isEmpty && removed.isEmpty && unknown.isEmpty }

    /// Follows one statement and returns the tables it is about. `wanted` has
    /// the ids of what it adds.
    @discardableResult
    fileprivate mutating func follow(_ changes: [SchemaChange], toward wanted: SchemaDesign) -> Set<UUID> {
        self.changes += changes
        // One ALTER TABLE of MySQL calls every column by the name it has
        // before the statement, so that two can swap their names.
        let before = Dictionary(tables.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var followed: Set<UUID> = []
        for change in changes {
            let ref = TableRef(database: change.table.database, name: change.table.name)
            if case .createTable(_, let spec) = change {
                let known = removed.union(tables.map(\.id))
                guard let design = wanted.tables.first(where: { $0.plainRef == ref && !known.contains($0.id) }) else { continue }
                tables.append(Self.table(design, as: spec))
                made.insert(design.id)
                followed.insert(design.id)
                continue
            }
            guard let place = tables.firstIndex(where: { $0.plainRef == ref }) else { continue }
            let id = tables[place].id
            followed.insert(id)
            if case .dropTable = change {
                tables.remove(at: place)
                removed.insert(id)
            } else if let former = before[id] {
                tables[place].follow(change, from: former, toward: wanted.tables.first { $0.id == id })
            }
        }
        let built = Set(changes.compactMap { change -> String? in
            if case .createIndex(_, let index) = change { index.name } else { nil }
        })
        for place in tables.indices where followed.contains(tables[place].id) {
            if let former = before[tables[place].id] { tables[place].renameUses(since: former, besides: built) }
        }
        touched.formUnion(followed.subtracting(removed))
        touched.subtract(removed)
        return followed
    }

    fileprivate mutating func leaveOpen(_ ids: Set<UUID>) { unknown.formUnion(ids) }

    /// All statements ran, so these tables are what was wanted.
    fileprivate mutating func settle(_ ids: Set<UUID>, as wanted: SchemaDesign) {
        for place in tables.indices where ids.contains(tables[place].id) {
            let id = tables[place].id
            if let design = wanted.tables.first(where: { $0.id == id }) { tables[place] = design }
        }
    }

    /// Without its indexes, which are statements of their own, and without the
    /// keys that are added later.
    private static func table(_ design: TableDesign, as spec: TableSpec) -> TableDesign {
        var table = design
        let names = Set(spec.columns.map(\.name))
        table.columns.removeAll { !names.contains($0.name) }
        table.indexes = []
        table.foreignKeys.removeAll { key in !spec.foreignKeys.contains { $0.isSame(as: key) } }
        return table
    }
}

/// How far a run came that ended with an error, by the positions of its
/// statements.
struct RunReach: Equatable {
    /// How many of the first ones are in the database for certain.
    let applied: Int
    /// Those that may be or not.
    let open: Range<Int>

    /// `error` is nil when all of the `count` statements ran.
    ///
    /// The error counts statements by their position. When it was thrown for
    /// another number of them, nobody can tell which ones it means, so all of
    /// them are open. Taken by position all the same, a statement that removed
    /// a column could stay planned after it ran.
    init(of count: Int, endedBy error: (any Error)?) {
        var applied: Int
        var open = 0..<0
        let all = 0..<count
        let unfinished = error as? UnfinishedChangeError
        // Looked up after the stop: the step did not do its work.
        let isUndone = if case .invalidIndex? = unfinished?.remains { true } else { false }
        switch unfinished?.cause ?? error {
        case nil: applied = count
        case let partial as PartialApplyError where partial.total != count:
            applied = 0
            open = all
        case let undone as UndoneApplyError where undone.failedMayBeApplied && undone.total != count:
            applied = 0
            open = all
        case let partial as PartialApplyError:
            applied = partial.applied.count
            if partial.failedMayBeApplied, !isUndone { open = applied..<applied + 1 }
        case let undone as UndoneApplyError:
            applied = 0
            if undone.failedMayBeApplied, !isUndone { open = undone.failedAt.index..<undone.failedAt.index + 1 }
        case is UnconfirmedApplyError:
            applied = 0
            open = all
        default: applied = 0
        }
        // The stop came when this step had done its work.
        if case .completedStep(let done, let total)? = unfinished?.remains {
            (applied, open) = total == count ? (done, 0..<0) : (0, all)
        }
        self.applied = applied
        self.open = open.clamped(to: all)
    }
}

extension TableAlteration {
    /// What is in the database after `statements`, those of this alteration,
    /// ended with `error`; nil when all of them ran. The limits on waiting are
    /// not counted by the error, so `statements` has to come without them.
    public func run(of statements: [PlannedStatement], endedBy error: (any Error)?) -> SchemaRun {
        let reach = RunReach(of: statements.count, endedBy: error)
        // The names of columns in its indexes and keys are those of the
        // statements.
        let wanted = edited.settled(from: original, driver: driver)
        var run = SchemaRun(tables: original.tables)
        var notFollowed: Set<UUID> = []
        for statement in statements.prefix(reach.applied) {
            let tables = run.follow(statement.changes, toward: wanted)
            if statement.changes.contains(where: \.isNotFollowed) { notFollowed.formUnion(tables) }
        }
        if reach.applied == statements.count { run.settle(notFollowed, as: wanted) } else { run.leaveOpen(notFollowed) }
        var further = run
        for statement in statements[reach.open] {
            run.leaveOpen(further.follow(statement.changes, toward: wanted))
        }
        return run
    }
}

private extension SchemaChange {
    /// Whether the table has to be read again to know what became of it, when
    /// others of the run did not follow.
    var isNotFollowed: Bool {
        switch self {
        case .addKey, .dropKey, .addCheck, .dropCheck, .renameConstraint, .rebuildTable: true
        case .createTable, .dropTable, .renameTable, .addColumn, .dropColumn, .renameColumn, .alterColumn, .createIndex, .dropIndex,
             .renameIndex, .addForeignKey, .dropForeignKey: false
        }
    }
}

private extension TableDesign {
    /// `former` is the table before the statement that `change` is part of.
    mutating func follow(_ change: SchemaChange, from former: TableDesign, toward wanted: TableDesign?) {
        let names = ColumnNames(former.columns)
        switch change {
        case .createTable, .dropTable: break
        // Their tables are read again, see `isNotFollowed`.
        case .addKey, .dropKey, .addCheck, .dropCheck, .renameConstraint, .rebuildTable: break
        case .renameTable(_, let name): self.name = name
        case .addColumn(_, let spec):
            let known = Set(columns.map(\.id))
            if let column = wanted?.columns.first(where: { $0.name == spec.name && !known.contains($0.id) }) { columns.append(column) }
        case .dropColumn(_, let spec):
            guard let id = names.id(of: spec.name) else { return }
            columns.removeAll { $0.id == id }
            // Only PostgreSQL still has any here: it drops them with the
            // column (https://www.postgresql.org/docs/current/sql-altertable.html).
            let (oldIndexes, oldKeys) = (Set(former.indexes.map(\.id)), Set(former.foreignKeys.map(\.id)))
            indexes.removeAll { oldIndexes.contains($0.id) && $0.columns.contains(spec.name) }
            foreignKeys.removeAll { key in oldKeys.contains(key.id) && key.pairs.contains { $0.column == spec.name } }
        case .renameColumn(_, let from, let to):
            guard let id = names.id(of: from) else { return }
            BlockedEdit.update(id, in: &columns) { $0.name = to }
        case .alterColumn(_, let from, let to):
            guard let id = names.id(of: from.name) else { return }
            BlockedEdit.update(id, in: &columns) { column in
                column.name = to.name
                column.type = to.type
                column.isNullable = to.isNullable
                column.defaultValue = to.defaultValue
            }
        case .createIndex(_, let spec):
            guard var index = wanted?.indexes.first(where: { $0.name == spec.name }) else { return }
            index.columns = spec.columns
            indexes.removeAll { $0.id == index.id }
            indexes.append(index)
        case .dropIndex(_, let spec): indexes.removeAll { $0.name == spec.name }
        case .renameIndex(_, let from, let to):
            guard let id = former.indexes.first(where: { $0.name == from })?.id else { return }
            BlockedEdit.update(id, in: &indexes) { $0.name = to }
        case .addForeignKey(_, let spec):
            let known = Set(foreignKeys.map(\.id))
            if let key = wanted?.foreignKeys.first(where: { !known.contains($0.id) && spec.isSame(as: $0) }) { foreignKeys.append(key) }
        case .dropForeignKey(_, let spec):
            guard let place = foreignKeys.firstIndex(where: { spec.isSame(as: $0) }) else { return }
            foreignKeys.remove(at: place)
        }
    }

    /// The server lets the indexes and keys that were there follow a renamed
    /// column. Those that the statement `built` have the new names already.
    mutating func renameUses(since former: TableDesign, besides built: Set<String>) {
        let names = ColumnNames(former.columns)
        let now = Dictionary(columns.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        func name(_ column: String) -> String { names.id(of: column).flatMap { now[$0] } ?? column }
        for place in indexes.indices where !built.contains(indexes[place].name) {
            indexes[place].columns = indexes[place].columns.map(name)
        }
        let oldKeys = Set(former.foreignKeys.map(\.id))
        for place in foreignKeys.indices where oldKeys.contains(foreignKeys[place].id) {
            for pair in foreignKeys[place].pairs.indices {
                foreignKeys[place].pairs[pair].column = name(foreignKeys[place].pairs[pair].column)
            }
        }
    }
}

private extension ForeignKeySpec {
    /// Whether it describes `key`: by the name of the constraint, and by what
    /// it is on where the design has none. The statement can give it one.
    func isSame(as key: ForeignKeyDesign) -> Bool {
        if let constraintName, let name = key.constraintName { return constraintName == name }
        return key.constraintName == nil && pairs == key.pairs && referencedTable == key.referencedTable
    }
}
