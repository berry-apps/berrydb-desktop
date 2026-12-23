import BerryDriverKit
import Foundation

public struct ColumnDesign: Sendable, Equatable, Identifiable {
    public var id = UUID()
    public var name: String
    public var type: String
    public var isNullable: Bool
    public var isPrimaryKey: Bool
    /// Raw SQL default fragment (e.g. `0`, `'x'`, `CURRENT_TIMESTAMP`), or nil.
    public var defaultValue: String?

    public init(
        id: UUID = UUID(),
        name: String = "",
        type: String = "TEXT",
        isNullable: Bool = true,
        isPrimaryKey: Bool = false,
        defaultValue: String? = nil
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.isNullable = isNullable
        self.isPrimaryKey = isPrimaryKey
        self.defaultValue = defaultValue
    }
}

public struct IndexDesign: Sendable, Equatable, Identifiable {
    public var id = UUID()
    public var name: String
    public var columns: [String]
    public var isUnique: Bool

    public init(id: UUID = UUID(), name: String = "", columns: [String] = [], isUnique: Bool = false) {
        self.id = id
        self.name = name
        self.columns = columns
        self.isUnique = isUnique
    }
}

public struct ForeignKeyDesign: Sendable, Equatable, Identifiable {
    public var id = UUID()
    public var column: String
    /// Nil means the schema of the table that holds the key.
    public var referencedSchema: String?
    public var referencedTable: String
    public var referencedColumn: String
    /// Nil when the key was read from a table and its action was not.
    public var onDelete: ForeignKeyAction?
    public var onUpdate: ForeignKeyAction?

    public init(
        id: UUID = UUID(),
        column: String = "",
        referencedSchema: String? = nil,
        referencedTable: String = "",
        referencedColumn: String = "",
        onDelete: ForeignKeyAction? = .noAction,
        onUpdate: ForeignKeyAction? = .noAction
    ) {
        self.id = id
        self.column = column
        self.referencedSchema = referencedSchema
        self.referencedTable = referencedTable
        self.referencedColumn = referencedColumn
        self.onDelete = onDelete
        self.onUpdate = onUpdate
    }

    var isComplete: Bool { ![column, referencedTable, referencedColumn].contains(where: \.isBlank) }
}

/// A table definition as the table designer edits it. For a new table it
/// becomes the changes that create it, for an existing one `DesignEditDiff`
/// compares it with the original; the driver's `SchemaChangeEmitter` writes
/// either, and the statements are shown before they run.
public struct TableDesign: Sendable, Equatable {
    public var name: String
    public var database: String?
    /// Same meaning as `TableRef.catalog`; for a new table, the database the
    /// designer was opened for.
    public var catalog: String?
    public var columns: [ColumnDesign]
    public var indexes: [IndexDesign]
    public var foreignKeys: [ForeignKeyDesign]

    public init(
        name: String = "",
        database: String? = nil,
        columns: [ColumnDesign] = [],
        indexes: [IndexDesign] = [],
        foreignKeys: [ForeignKeyDesign] = [],
        catalog: String? = nil
    ) {
        self.name = name
        self.database = database
        self.catalog = catalog
        self.columns = columns
        self.indexes = indexes
        self.foreignKeys = foreignKeys
    }

    /// Reconstructs a design from an introspected table, for the ALTER
    /// designer and the CREATE TABLE of the SQL export. Column types come
    /// from `declaredType`, so the generated CREATE mirrors the source schema.
    public init(detail: TableDetail) {
        self.init(
            name: detail.ref.name,
            database: detail.ref.database,
            columns: detail.columns.map {
                ColumnDesign(
                    name: $0.name, type: $0.declaredType,
                    isNullable: $0.isNullable, isPrimaryKey: $0.isPrimaryKey,
                    defaultValue: $0.defaultValue
                )
            },
            indexes: detail.indexes.map {
                IndexDesign(name: $0.name, columns: $0.columns, isUnique: $0.isUnique)
            },
            foreignKeys: detail.foreignKeys.map {
                ForeignKeyDesign(
                    column: $0.column,
                    referencedSchema: $0.referencedSchema,
                    referencedTable: $0.referencedTable,
                    referencedColumn: $0.referencedColumn,
                    onDelete: $0.onDelete,
                    onUpdate: $0.onUpdate
                )
            },
            catalog: detail.ref.catalog
        )
    }

    var ref: TableRef { TableRef(database: database, name: name, catalog: catalog) }

    /// Why no statement can be written for the design. The UI translates it.
    public enum ValidationError: Sendable, Hashable, CaseIterable {
        case nameMissing
        case noColumns
        case duplicateColumns
    }

    /// Reasons the design can't be applied yet — drives the designer's
    /// disabled Apply button and inline warnings. Empty = valid.
    public var validationErrors: [ValidationError] {
        var errors: [ValidationError] = []
        if name.trimmingCharacters(in: .whitespaces).isEmpty {
            errors.append(.nameMissing)
        }
        let named = columns.filter { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }
        if named.isEmpty {
            errors.append(.noColumns)
        }
        let lowered = named.map { $0.name.lowercased() }
        if Set(lowered).count != lowered.count {
            errors.append(.duplicateColumns)
        }
        return errors
    }

    public var isValid: Bool { validationErrors.isEmpty }

    // MARK: - Referenced tables

    /// Those of `tables` that a foreign key of this table can reference. On
    /// SQL Server a key cannot leave its database
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-table-transact-sql),
    /// and the listed one can change while a designer is open.
    public func referenceChoices(among tables: [TableRef]) -> [TableRef] {
        guard let catalog else { return tables }
        return tables.filter { ($0.catalog ?? catalog) == catalog }
    }

    /// The `referencedSchema` of a key that is to reference `table`. It names
    /// the schema even when it is this table's own, because a new table can
    /// still be moved to another one. On MySQL and MariaDB, where a schema is
    /// a database and the designer cannot move a table, the own database is
    /// nil.
    public func referencedSchema(for table: TableRef, driver: DriverID) -> String? {
        driver == .mysql && table.database == (database ?? catalog) ? nil : table.database
    }

    // MARK: - DDL generation (SQL preview + apply)

    /// The changes that create the table, then its indexes. Rows of the form
    /// that are not filled in are left out and listed as blocked, since the
    /// table would be created without them. No changes for a table without
    /// columns, which `validationErrors` reports.
    public func creationPlan(for driver: DriverID) -> SchemaChangePlan {
        guard driver.schemaChangeEmitter != nil else {
            return SchemaChangePlan(blocked: [BlockedEdit(subject: .table, name: name, reason: .unsupportedEngine)])
        }
        let named = columns.filter { !$0.name.isBlank }
        guard !named.isEmpty else { return SchemaChangePlan() }
        func isComplete(_ index: IndexDesign) -> Bool { !index.name.isBlank && !IndexSpec(index).columns.isEmpty }

        let spec = TableSpec(
            columns: named.map(ColumnSpec.init), foreignKeys: foreignKeys.filter(\.isComplete).map(ForeignKeySpec.init)
        )
        let unnamed = columns.filter(\.name.isBlank).map {
            BlockedEdit(subject: .column($0.id), name: "", reason: .incomplete)
        }
        let unfinishedIndexes = indexes.filter { !isComplete($0) }.map {
            BlockedEdit(subject: .index($0.id), name: $0.name, reason: .incomplete)
        }
        let unfinishedKeys = foreignKeys.filter { !$0.isComplete }.map {
            BlockedEdit(subject: .foreignKey($0.id), name: $0.column, reason: .incomplete)
        }
        var changes: [SchemaChange] = [.createTable(ref, spec)]
        for index in indexes where isComplete(index) { changes.append(.createIndex(ref, IndexSpec(index))) }
        return SchemaChangePlan(
            changes: changes,
            blocked: unnamed + unfinishedIndexes + unfinishedKeys
        )
    }

    /// CREATE TABLE followed by CREATE INDEX statements: what the review
    /// shows and `apply` executes. Empty for an engine without them.
    public func plannedStatements(driver: DriverID, dialect: any SQLDialect) throws -> [PlannedStatement] {
        try driver.schemaChangeEmitter?.statements(for: creationPlan(for: driver), dialect: dialect) ?? []
    }

    public func statements(driver: DriverID, dialect: any SQLDialect) throws -> [String] {
        try plannedStatements(driver: driver, dialect: dialect).map(\.sql)
    }

    // MARK: - Apply

    /// Runs the generated DDL through the single SQL path, in one
    /// transaction where the engine undoes schema changes with it; elsewhere
    /// a failure after the first statement is a `PartialApplyError`. Returns
    /// statements executed.
    /// The statements are approved as one request: `authorization` when the
    /// caller holds one, otherwise one prompt now. Throws
    /// `DriverError.cancelled` when refused, and `BlockedEditsError` without
    /// sending anything when a row of the design is not filled in.
    @discardableResult
    public func apply(on session: Session, authorization: WriteAuthorization? = nil) async throws -> Int {
        let blocked = creationPlan(for: session.config.driver).blocked
        guard blocked.isEmpty else { throw BlockedEditsError(edits: blocked) }
        let session = session.requiring(database: catalog)
        let sqls = try statements(driver: session.config.driver, dialect: session.dialect)
        guard !sqls.isEmpty else { return 0 }
        let approval = try await QueryService.authorization(for: sqls, on: session, given: authorization)
        return try await TransactionScope.run(sqls, on: session, changesSchema: true, authorization: approval)
    }
}
