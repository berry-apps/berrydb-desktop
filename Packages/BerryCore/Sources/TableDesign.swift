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
    /// The column as it was read from its server; nil for a new one. An edit
    /// leaves it as it is.
    public var definition: ColumnDefinition?
    /// As in `ColumnSpec`, for a new column.
    public var placement: String?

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
    /// What an existing index has beyond what the designer shows, such as a
    /// filter, in the words of SQL. Built again from what is shown, it would
    /// lose that. Nil when the server did not give all of it.
    public var extras: [String]? = []
    /// As in `IndexSpec`. The designer leaves it empty and has `extras`.
    public var wording: IndexWording?
    /// Nil for an index of its own.
    public var constraint: IndexConstraint?

    var isComplete: Bool { !name.isBlank && (wording != nil || columns.contains { !$0.isBlank }) }

    /// Whether its build on PostgreSQL did not end: the server keeps the index
    /// up to date and uses it for no query.
    public var isIncomplete: Bool { extras?.contains(TableRules.Index.incomplete) == true }

    public init(id: UUID = UUID(), name: String = "", columns: [String] = [], isUnique: Bool = false) {
        self.id = id
        self.name = name
        self.columns = columns
        self.isUnique = isUnique
    }
}

public struct ForeignKeyDesign: Sendable, Equatable, Identifiable {
    /// A column of the table and the one it refers to.
    public struct Pair: Sendable, Hashable {
        public var column: String
        public var referencedColumn: String

        public init(column: String = "", referencedColumn: String = "") {
            self.column = column
            self.referencedColumn = referencedColumn
        }
    }

    public var id = UUID()
    /// The name of the constraint, nil when the server is to choose one or
    /// did not give it.
    public var constraintName: String?
    /// In the key's own order, and never empty.
    public var pairs: [Pair]
    /// Nil means the schema of the table that holds the key.
    public var referencedSchema: String?
    public var referencedTable: String
    /// Nil when the key was read from a table and its action was not.
    public var onDelete: ForeignKeyAction?
    public var onUpdate: ForeignKeyAction?
    /// As in `ForeignKeyConstraint`.
    public var match: String?
    public var attributes: String?
    /// What an existing key is that no statement of this app makes again, in
    /// the words of SQL.
    public var obstacle: String?
    /// Whether the server said all that `obstacle` depends on.
    public var isReadWhole = true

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
        pairs = [Pair(column: column, referencedColumn: referencedColumn)]
        self.referencedSchema = referencedSchema
        self.referencedTable = referencedTable
        self.onDelete = onDelete
        self.onUpdate = onUpdate
    }

    /// `properties` is what `TableRulesReading.foreignKeyProperties` says of
    /// the key, nil when that was not read.
    init(_ key: ForeignKeyConstraint, properties: [String]? = []) {
        self.init(
            referencedSchema: key.target.database, referencedTable: key.target.name, onDelete: key.onDelete, onUpdate: key.onUpdate
        )
        constraintName = key.name
        if !key.pairs.isEmpty {
            pairs = key.pairs.map { Pair(column: $0.column, referencedColumn: $0.referencedColumn ?? "") }
        }
        match = key.match
        attributes = key.attributes
        if key.matchesPeriod {
            obstacle = "PERIOD"
        } else if let columns = key.onDeleteColumns {
            obstacle = "ON DELETE \(key.onDelete?.rawValue ?? "") (\(columns.joined(separator: ", ")))"
        } else if key.isEnforced == false {
            obstacle = "NOT ENFORCED"
        } else if key.isValidated == false {
            obstacle = "NOT VALID"
        } else {
            obstacle = properties?.first
        }
        isReadWhole = properties != nil
    }

    /// The first pair, which is the whole of most keys.
    public var column: String {
        get { pairs.first?.column ?? "" }
        set { if pairs.isEmpty { pairs = [Pair(column: newValue)] } else { pairs[0].column = newValue } }
    }

    public var referencedColumn: String {
        get { pairs.first?.referencedColumn ?? "" }
        set { if pairs.isEmpty { pairs = [Pair(referencedColumn: newValue)] } else { pairs[0].referencedColumn = newValue } }
    }

    var isComplete: Bool {
        !referencedTable.isBlank && !pairs.isEmpty && pairs.allSatisfy { !$0.column.isBlank && !$0.referencedColumn.isBlank }
    }

    /// What the key is called on screen.
    var title: String { pairs.map(\.column).joined(separator: ", ") }
}

/// A table definition as the table designer edits it. For a new table it
/// becomes the changes that create it, for an existing one `DesignEditDiff`
/// compares it with the original; the driver's `SchemaChangeEmitter` writes
/// either, and the statements are shown before they run.
public struct TableDesign: Sendable, Equatable, Identifiable {
    /// The same for a table and its edited copy, whatever name that gets.
    public var id = UUID()
    public var name: String
    public var database: String?
    /// Same meaning as `TableRef.catalog`; for a new table, the database the
    /// designer was opened for.
    public var catalog: String?
    public var columns: [ColumnDesign]
    public var indexes: [IndexDesign]
    public var foreignKeys: [ForeignKeyDesign]
    /// Nil for a new table, on an engine that does not change keys, and when
    /// the server did not give them.
    public var keys: KeyFacts?
    /// Nil for the same reasons.
    public var checks: [CheckDesign]?
    /// What uses the columns of an existing table and is not shown in the
    /// designer. Nil when the server did not give it. An edit leaves it as it
    /// is.
    public var dependents: [ColumnDependent]? = []
    /// Of a new table.
    public var options = TableOptions()
    /// Constraints of a new table that are written out whole, beside `keys`
    /// and those of `indexes`.
    public var writtenKeys: [KeySpec] = []
    /// What making the table again takes, for a table of a SQLite file. An
    /// edit leaves it as it is.
    package var rebuildSource: SQLiteTableSource?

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

    /// The table as it is now, with what its changes have to know. Every
    /// comparison of two reads of one table goes through this.
    package static func load(_ ref: TableRef, from introspector: any Introspector) async throws -> TableDesign {
        var design = TableDesign(detail: try await introspector.tableDetail(ref))
        if let reader = introspector as? any ColumnDefinitionReading {
            design.take(try await orNil { try await reader.columnDefinitions(of: ref) } ?? [])
        }
        if let reader = introspector as? any TableRulesReading {
            // A key as a whole and with its name, which `tableDetail` leaves
            // out.
            if let keys = try await orNil({ try await reader.foreignKeyConstraints(.from([ref])) }) {
                var properties: [String: [String]]? = [:]
                if !keys.isEmpty { properties = try await orNil { try await reader.foreignKeyProperties(of: ref) } ?? nil }
                design.foreignKeys = keys.map { key in
                    ForeignKeyDesign(key, properties: properties.map { $0[key.name ?? ""] ?? [] })
                }
            }
            let rules = try await orNil { try await reader.rulesWithoutKeys(of: [ref])[ref] } ?? nil
            let properties = try await orNil { try await reader.indexProperties(of: ref) } ?? nil
            for place in design.indexes.indices {
                let name = design.indexes[place].name
                let index = rules?.indexes.first { $0.name == name }
                design.indexes[place].extras = properties.flatMap { index?.extras(and: $0[name] ?? []) }
            }
            if let reader = introspector as? any TableCheckReading, let rules {
                try await design.takeConstraints(rules, properties: properties, of: ref, from: reader)
            }
            let names = design.columns.map(\.name)
            design.dependents = try await orNil { try await reader.columnDependents(of: ref, columns: names, rules: rules) } ?? nil
        }
        if let reader = introspector as? any TableSourceReading {
            design.rebuildSource = try await orNil { try await reader.tableSource(of: ref) } ?? nil
        }
        return design
    }

    /// Nil when the server refuses the query. The design then opens without
    /// what it asked for, and the edits that need it are blocked. A lock or a
    /// time limit says nothing of the table, and a deadlock can have undone
    /// the transaction the read is part of, so those stay errors.
    static func orNil<Value>(_ read: () async throws -> Value) async throws -> Value? {
        do {
            return try await read()
        } catch let error as DriverError {
            guard case .queryFailed(_, let code, let fields) = error else { throw error }
            if let code, passingCodes.contains(code) { throw error }
            if let state = fields?.code, passingStates.contains(state) { throw error }
            return nil
        }
    }

    /// Lock timeouts and deadlocks of SQL Server (1205, 1222) and MySQL
    /// (1205, 1213), and with the time limit those of PostgreSQL
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/database-engine-events-and-errors,
    /// https://dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html,
    /// https://www.postgresql.org/docs/current/errcodes-appendix.html).
    private static let passingCodes: Set<Int32> = [1205, 1213, 1222]
    private static let passingStates: Set<String> = ["40P01", "55P03", "57014"]

    /// The type and the default become the server's own text: some
    /// introspection queries leave out a length or the quotes of a default.
    mutating func take(_ definitions: [ColumnDefinition]) {
        let byName = Dictionary(definitions.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        for index in columns.indices {
            guard let definition = byName[columns[index].name] else { continue }
            columns[index].definition = definition
            columns[index].type = definition.type
            columns[index].isNullable = definition.isNullable
            columns[index].defaultValue = definition.defaultValue
        }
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
        DesignEditDiff.plan(original: SchemaDesign(tables: []), edited: SchemaDesign(tables: [self]), driver: driver)
    }

    /// The rows of the form that are not filled in.
    var unfinishedRows: [BlockedEdit] {
        columns.filter(\.name.isBlank).map { BlockedEdit(subject: .column($0.id), name: "", reason: .incomplete) }
            + indexes.filter { !$0.isComplete }.map { BlockedEdit(subject: .index($0.id), name: $0.name, reason: .incomplete) }
            + foreignKeys.filter { !$0.isComplete }.map {
                BlockedEdit(subject: .foreignKey($0.id), name: $0.title, reason: .incomplete)
            }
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
        try await TableAlteration(
            original: SchemaDesign(tables: []), edited: SchemaDesign(tables: [self]), driver: session.config.driver
        ).apply(on: session, authorization: authorization)
    }
}
