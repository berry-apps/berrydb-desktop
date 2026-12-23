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
public struct ChangeSet: Sendable {
    public typealias RowKey = [String: BerryValue]

    public enum Change: Equatable, Sendable {
        case update(pk: RowKey, column: String, value: BerryValue)
        case insert(values: RowKey)
        case delete(pk: RowKey)
    }

    public let table: TableRef
    public let pkColumns: [String]
    /// Column types as the catalog names them, by column name. The columns of
    /// a query result do not say enough: SQL Server's driver reports both
    /// `nvarchar` and `varchar` as `varchar`. A column that is missing here
    /// has an unknown type, which a dialect must take as such.
    public let catalogTypes: [String: String]
    public private(set) var changes: [Change] = []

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

    /// Coalesces repeated edits of the same cell — the last value wins.
    public mutating func stageUpdate(pk: RowKey, column: String, value: BerryValue) {
        changes.removeAll {
            if case .update(let existingPK, let existingColumn, _) = $0 {
                return existingPK == pk && existingColumn == column
            }
            return false
        }
        changes.append(.update(pk: pk, column: column, value: value))
    }

    public mutating func stageInsert(values: RowKey) {
        changes.append(.insert(values: values))
    }

    /// Deleting a row drops any pending updates for it — they would target a
    /// row that no longer exists.
    public mutating func stageDelete(pk: RowKey) {
        changes.removeAll {
            if case .update(let existingPK, _, _) = $0 {
                return existingPK == pk
            }
            return false
        }
        // Idempotent: a second delete of the same row is a no-op.
        guard !changes.contains(.delete(pk: pk)) else { return }
        changes.append(.delete(pk: pk))
    }

    public mutating func clear() {
        changes.removeAll()
    }

    /// Drops the first `count` changes in staging order, the order `apply`
    /// runs them in: those a save that stopped part-way has saved.
    public mutating func removeFirst(_ count: Int) {
        changes.removeFirst(min(count, changes.count))
    }

    // MARK: - SQL generation (SQL preview + apply)

    /// One statement per change, in staging order — this is exactly what the
    /// SQL preview shows and what `apply` executes.
    public func statements(dialect: any SQLDialect) -> [String] {
        changes.map { change in
            switch change {
            case .update(let pk, let column, let value):
                return "UPDATE \(dialect.qualifiedName(of: table)) SET "
                    + "\(dialect.quoteIdentifier(column)) = \(dialect.literal(value))"
                    + " WHERE " + whereClause(pk: pk, dialect: dialect)
            case .insert(let values):
                let columns = values.keys.sorted()
                if let writer = dialect as? any InsertStatementWriting {
                    return writer.insertStatement(into: table, values: columns.map { ($0, values[$0]!) })
                }
                let names = columns.map(dialect.quoteIdentifier).joined(separator: ", ")
                let rendered = columns.map { dialect.literal(values[$0]!) }.joined(separator: ", ")
                return "INSERT INTO \(dialect.qualifiedName(of: table)) (\(names)) VALUES (\(rendered))"
            case .delete(let pk):
                return "DELETE FROM \(dialect.qualifiedName(of: table))"
                    + " WHERE " + whereClause(pk: pk, dialect: dialect)
            }
        }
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

    /// Runs every statement in one `TransactionScope`; any failure rolls
    /// back and rethrows. On an engine without transactions a failure after
    /// the first statement is a `PartialApplyError`, which says which edits
    /// stay, and `onSaved` counts them on the way (`TransactionScope.run`).
    /// Returns the number of executed statements. `authorization` is the
    /// approval of these statements by whoever showed them, the review sheet
    /// for a grid. Without one they are approved here as one request; throws
    /// `DriverError.cancelled` when refused.
    @discardableResult
    public func apply(
        on session: Session, authorization: WriteAuthorization? = nil, onSaved: (@Sendable (Int) async -> Void)? = nil
    ) async throws -> Int {
        guard !isEmpty else { return 0 }
        let session = session.requiring(database: table.catalog)
        let sqls = statements(dialect: session.dialect)
        let approval = try await QueryService.authorization(for: sqls, on: session, given: authorization)
        return try await TransactionScope.run(sqls, on: session, authorization: approval, onSaved: onSaved)
    }
}
