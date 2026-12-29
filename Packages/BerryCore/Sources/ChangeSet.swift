import BerryDriverKit
import Foundation

/// Staged grid edits.
///
/// Every mutation is keyed by the row's primary key; tables without a
/// PK/unique key stay read-only (`canEdit == false`), matching the safety
/// rule in the flow. Nothing touches the DBMS until `apply`, which runs the
/// statements through the single QueryService path, inside one transaction
/// where the engine has them and one by one where it has none. The grid shows
/// `statements(dialect:)` for review first and applies the same change set,
/// so what was read is what runs.
///
/// Another client can change a row between the read and the save. Where a
/// transaction can undo the save, an UPDATE therefore finds its row by the key
/// and by the values the edited columns were read with, and `apply` looks at
/// how many rows each statement changed.
public struct ChangeSet: Sendable {
    public typealias RowKey = [String: BerryValue]

    public enum Change: Equatable, Sendable {
        /// All edits of one row, so that it is saved by one statement. Apart,
        /// a change of the key would hide the row from the edits after it.
        case update(pk: RowKey, cells: [Cell])
        case insert(values: RowKey)
        case delete(pk: RowKey)
    }

    /// One edited column of a stored row.
    public struct Cell: Equatable, Sendable {
        public let column: String
        public var value: BerryValue
        /// What the column held when it was read, or nil when the save is not
        /// to depend on it.
        public var original: BerryValue?

        public init(column: String, value: BerryValue, original: BerryValue? = nil) {
            self.column = column
            self.value = value
            self.original = original
        }
    }

    public let table: TableRef
    public let pkColumns: [String]
    /// Column types as the catalog names them, by column name. The columns of
    /// a query result do not say enough: SQL Server's driver reports both
    /// `nvarchar` and `varchar` as `varchar`. A column that is missing here
    /// has an unknown type, which a dialect must take as such.
    public let catalogTypes: [String: String]
    public private(set) var changes: [Change] = []
    /// How a row is written with the values of its generated columns, for one
    /// that is put back.
    var insertRules = TableInsertRules()
    /// What the rows with these keys have to hold. Written into the UPDATE
    /// of an engine without transactions; elsewhere the rows are read first
    /// (`SaveObserver`).
    var expected: [RowKey: [Cell]] = [:]
    /// `QueryStats.timestampZones` of the rows. A save in another zone is
    /// refused when it has a time without one. Empty compares nothing.
    public var timestampZones: Set<String> = []

    public init(table: TableRef, pkColumns: [String], catalogTypes: [String: String] = [:]) {
        self.table = table
        self.pkColumns = pkColumns
        self.catalogTypes = catalogTypes
    }

    /// Edits of `table`, keyed by the primary key `columns` declare.
    public init(table: TableRef, columns: [ColumnInfo]) {
        self.init(
            table: table,
            pkColumns: columns.filter(\.isPrimaryKey).map(\.name),
            catalogTypes: Dictionary(columns.map { ($0.name, $0.declaredType) }, uniquingKeysWith: { first, _ in first })
        )
    }

    /// Editing requires a primary key — otherwise a WHERE clause could match
 /// more rows than the one the user touched.
    public var canEdit: Bool { !pkColumns.isEmpty }
    public var isEmpty: Bool { changes.isEmpty }
    public var count: Int { changes.count }

    // MARK: - Staging

    /// Joins the edits of a row, the last value of a cell winning. The row
    /// moves behind the changes staged before. `original` is the value the
    /// cell was read with; for a cell staged before, the one given then stays.
    public mutating func stageUpdate(pk: RowKey, column: String, value: BerryValue, original: BerryValue? = nil) {
        var cells: [Cell] = []
        if let index = changes.firstIndex(where: { $0.updates(pk) }), case .update(_, let staged) = changes.remove(at: index) {
            cells = staged
        }
        if let index = cells.firstIndex(where: { $0.column == column }) {
            cells[index].value = value
        } else {
            cells.append(Cell(column: column, value: value, original: original))
        }
        changes.append(.update(pk: pk, cells: cells))
    }

    /// Takes back the edit of one cell. The row's other edits stay where they
    /// are; without any left there is no statement for the row.
    public mutating func unstageUpdate(pk: RowKey, column: String) {
        guard let index = changes.firstIndex(where: { $0.updates(pk) }), case .update(_, var cells) = changes[index]
        else { return }
        cells.removeAll { $0.column == column }
        if cells.isEmpty { changes.remove(at: index) } else { changes[index] = .update(pk: pk, cells: cells) }
    }

    /// Takes `row`, read again under the key `pk`, as what the row's edits
    /// were made on, so that they can be reviewed and saved over it.
    /// `uncompared` names the columns to leave out of the comparison from now
    /// on.
    public mutating func rebase(pk: RowKey, on row: SavedRowReader.Row, uncompared: [String] = []) {
        guard let index = changes.firstIndex(where: { $0.updates(pk) }), case .update(_, var cells) = changes[index]
        else { return }
        for position in cells.indices where cells[position].original != nil {
            let column = cells[position].column
            cells[position].original = uncompared.contains(column) ? nil : row.value(of: column)
        }
        changes[index] = .update(pk: pk, cells: cells)
    }

    public mutating func stageInsert(values: RowKey) {
        changes.append(.insert(values: values))
    }

    /// Deleting a row drops any pending updates for it — they would target a
    /// row that no longer exists.
    public mutating func stageDelete(pk: RowKey) {
        changes.removeAll { $0.updates(pk) }
        // Idempotent: a second delete of the same row is a no-op.
        guard !changes.contains(.delete(pk: pk)) else { return }
        changes.append(.delete(pk: pk))
    }

    /// Takes back every change of the rows with these keys.
    public mutating func unstage(_ keys: Set<RowKey>) {
        changes.removeAll { $0.key.map(keys.contains) ?? false }
    }

    public mutating func clear() {
        changes.removeAll()
    }

    /// The same table without a change.
    var emptied: ChangeSet {
        var other = self
        other.clear()
        return other
    }

    /// The key a row has once `cells` are saved.
    func key(_ key: RowKey, after cells: [Cell]) -> RowKey {
        var key = key
        for column in key.keys {
            if let cell = cells.first(where: { $0.column.caseInsensitiveCompare(column) == .orderedSame }) { key[column] = cell.value }
        }
        return key
    }

    // MARK: - SQL generation (SQL preview + apply)

    /// One statement per change, in staging order — this is exactly what the
    /// SQL preview shows and what `apply` executes.
    public func statements(dialect: any SQLDialect) -> [String] {
        changes.map { change in
            switch change {
            case .update(let pk, let cells):
                let conditions = [whereClause(pk: pk, dialect: dialect)] + originalConditions(cells, dialect: dialect)
                    + expectedConditions(pk, dialect: dialect)
                return "UPDATE \(dialect.qualifiedName(of: table)) \(setClause(cells, dialect: dialect))"
                    + " WHERE " + conditions.joined(separator: " AND ")
            case .insert(let values):
                let columns = values.keys.sorted()
                if let writer = dialect as? any InsertStatementWriting {
                    return writer.insertStatement(into: table, values: columns.map { ($0, values[$0]!) })
                }
                let names = columns.map(dialect.quoteIdentifier).joined(separator: ", ")
                let rendered = columns.map { written(values[$0]!, to: $0, dialect: dialect) }.joined(separator: ", ")
                let target = dialect.qualifiedName(of: table)
                let givesIdentity = insertRules.identityColumn.map(columns.contains) ?? false
                let rule = givesIdentity ? insertRules.identity : .ordinary
                let overriding = rule == .overridingSystemValue ? " OVERRIDING SYSTEM VALUE" : ""
                let insert = "INSERT INTO \(target) (\(names))\(overriding) VALUES (\(rendered))"
                guard rule == .identityInsert else { return insert }
                return "SET IDENTITY_INSERT \(target) ON; \(insert); SET IDENTITY_INSERT \(target) OFF"
            case .delete(let pk):
                return "DELETE FROM \(dialect.qualifiedName(of: table)) WHERE \(whereClause(pk: pk, dialect: dialect))"
            }
        }
    }

    private func setClause(_ cells: [Cell], dialect: any SQLDialect) -> String {
        if let writer = dialect as? any UpdateStatementWriting {
            return writer.setClause(cells.map { ($0.column, $0.value) })
        }
        return "SET " + cells.map { "\(dialect.quoteIdentifier($0.column)) = \(written($0.value, to: $0.column, dialect: dialect))" }
            .joined(separator: ", ")
    }

    private func written(_ value: BerryValue, to column: String, dialect: any SQLDialect) -> String {
        dialect.literalWriter(to: catalogType(of: column))(value)
    }

    /// The conditions under which the edited columns still hold what was
    /// read. None without a transaction: the edits before a refused one would
    /// stay, and the row could not be looked at before the save ends.
    func originalConditions(_ cells: [Cell], dialect: any SQLDialect) -> [String] {
        guard dialect.transactions.support == .sql else { return [] }
        return cells.compactMap { originalCondition($0, dialect: dialect) }
    }

    /// Nil where no statement of the change set turns it on.
    func identityInsertOff(dialect: any SQLDialect) -> String? {
        guard insertRules.identity == .identityInsert, let column = insertRules.identityColumn else { return nil }
        let givesIdentity = changes.contains { change in
            guard case .insert(let values) = change else { return false }
            return values[column] != nil
        }
        return givesIdentity ? "SET IDENTITY_INSERT \(dialect.qualifiedName(of: table)) OFF" : nil
    }

    private func expectedConditions(_ key: RowKey, dialect: any SQLDialect) -> [String] {
        guard dialect.transactions.support != .sql, let cells = expected[key] else { return [] }
        return cells.compactMap { originalCondition(Cell(column: $0.column, value: .null, original: $0.value), dialect: dialect) }
    }

    /// Nil for a key column, which the WHERE holds already.
    private func originalCondition(_ cell: Cell, dialect: any SQLDialect) -> String? {
        guard !isKey(cell.column), let original = cell.original else { return nil }
        return dialect.nullSafeEquals(cell.column, original, catalogType: catalogType(of: cell.column))
    }

    /// The column of an editor result can be spelled in another letter case
    /// than in the catalog.
    public func catalogType(of column: String) -> String? {
        catalogTypes[column]
            ?? catalogTypes.first { $0.key.caseInsensitiveCompare(column) == .orderedSame }?.value
    }

    /// Whether the catalog names the type `timestamp`, whose values MySQL
    /// stores as moments and shows in the time zone of the session
    /// (https://dev.mysql.com/doc/refman/8.4/en/datetime.html).
    func isTimestamp(_ column: String) -> Bool {
        catalogType(of: column).map(ReadValueExactness.typeName) == "timestamp"
    }

    func isKey(_ column: String) -> Bool {
        pkColumns.contains { $0.caseInsensitiveCompare(column) == .orderedSame }
    }

    /// The edited columns, by the position of their statement, whose change
    /// by another client the statement does not notice. Empty where no
    /// statement compares, on an engine without transactions.
    public func uncomparedColumns(dialect: any SQLDialect) -> [Int: [String]] {
        guard dialect.transactions.support == .sql else { return [:] }
        var columns: [Int: [String]] = [:]
        for (index, change) in changes.enumerated() {
            guard case .update(_, let cells) = change else { continue }
            let uncompared = cells.filter { !isKey($0.column) && originalCondition($0, dialect: dialect) == nil }
            if !uncompared.isEmpty { columns[index] = uncompared.map(\.column) }
        }
        return columns
    }

    /// The condition that finds the row with the key `pk`, as the statements
    /// above write it.
    func whereClause(pk: RowKey, dialect: any SQLDialect) -> String {
        pk.keys.sorted().map { column in
            let value = pk[column]!
            if case .null = value {
                return "\(dialect.quoteIdentifier(column)) IS NULL"
            }
            let literal = dialect.literal(value, catalogType: catalogTypes[column])
            return "\(dialect.quoteIdentifier(column)) = \(literal)"
        }
        .joined(separator: " AND ")
    }

 // MARK: - Apply

    /// What `apply` did.
    public struct Applied: Equatable, Sendable {
        /// How many statements ran.
        public let statements: Int
        /// How many rows to delete another client had deleted already.
        public let alreadyDeleted: Int
    }

    /// Runs every statement in one `TransactionScope`; any failure rolls
    /// back and rethrows. Each statement has to change the one row it is
    /// for: `RowConflictError` says which one did not, and nothing is saved.
    /// Inside a transaction that was already open only the statements of this
    /// change set are undone, and it stays open. `RepeatedHourError` refuses a
    /// time that the server could take for another moment, and
    /// `TimeZoneChangedError` one that was read in another time zone.
    ///
    /// On an engine without transactions the rows are not counted, and a
    /// failure after the first statement is a `PartialApplyError`, which says
    /// which edits stay; `onSaved` counts them on the way
    /// (`TransactionScope.run`).
    ///
    /// `authorization` is the approval of these statements by whoever showed
    /// them, the review sheet for a grid. Without one they are approved here
    /// as one request; throws `DriverError.cancelled` when refused.
    @discardableResult
    public func apply(
        on session: Session, authorization: WriteAuthorization? = nil, onSaved: (@Sendable (Int) async -> Void)? = nil,
        recorder: SaveRecorder? = nil
    ) async throws -> Applied {
        try await apply(on: session, authorization: authorization, onSaved: onSaved, observer: recorder)
    }

    func apply(
        on session: Session, authorization: WriteAuthorization?, onSaved: (@Sendable (Int) async -> Void)?,
        observer: (any SaveObserver)?
    ) async throws -> Applied {
        guard !isEmpty else { return Applied(statements: 0, alreadyDeleted: 0) }
        let session = session.requiring(database: table.catalog)
        let sqls = statements(dialect: session.dialect)
        let approval = try await QueryService.authorization(for: sqls, on: session, given: authorization)
        defer { if authorization == nil { approval.finish() } }
        guard session.supportsTransactions else {
            try await observer?.willSave(self, on: session, approval: approval)
            let ran = try await TransactionScope.run(sqls, on: session, authorization: approval, onSaved: onSaved)
            return Applied(statements: ran, alreadyDeleted: 0)
        }
        var options = TransactionScope.Options(authorization: approval)
        options.countsRows = true
        options.writes = true
        let check = RowCheck(changes: self, session: session, authorization: approval)
        let alreadyDeleted = try await TransactionScope.run(on: session, options: options) { runner in
            var alreadyDeleted = 0
            try await requireSingleMoments(on: session, authorization: approval)
            try await observer?.willSave(self, on: session, approval: approval)
            for (index, (change, sql)) in zip(changes, sqls).enumerated() {
                let rows = try await runner.runCounting(sql)
                if try await check.confirm(change, changedRows: rows) == .wasDeletedBefore { alreadyDeleted += 1 }
                try await observer?.didRun(index)
            }
            try await observer?.willCommit(self, on: session)
            return (alreadyDeleted, .commit)
        }.value
        return Applied(statements: sqls.count, alreadyDeleted: alreadyDeleted)
    }
}

extension ChangeSet.Change {
    /// The key of the stored row this changes; nil for a new row.
    public var key: ChangeSet.RowKey? {
        switch self {
        case .update(let key, _), .delete(let key): key
        case .insert: nil
        }
    }

    /// Whether this holds the edits of the row with the key `pk`.
    func updates(_ pk: ChangeSet.RowKey) -> Bool {
        if case .update(pk, _) = self { true } else { false }
    }
}
