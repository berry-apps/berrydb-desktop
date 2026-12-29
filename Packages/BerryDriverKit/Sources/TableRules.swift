import Foundation

/// What the server enforces and records about a table or view beyond the
/// names and types of `TableDetail`: the text of its constraints, how its
/// indexes are built, what its foreign keys do, and the query of a view.
///
/// Texts are the server's own. A value the server has and did not give, for
/// example to an account without the right to see it, is named in `unknown`;
/// a value that is neither set nor named there does not exist, apart from
/// `comment`. The JSON is what the app stores and what the assistant receives.
public struct TableRules: Codable, Sendable, Hashable {
    public struct Column: Codable, Sendable, Hashable {
        public enum Generation: String, Codable, Sendable { case stored, virtual }

        public let name: String
        /// Only when it is not the default of the table or the database.
        public var collation: String?
        public var comment: String?
        /// The expression of a generated column.
        public var expression: String?
        public var generation: Generation?
        /// How an identity, `AUTO_INCREMENT` or `AUTOINCREMENT` column is
        /// declared.
        public var identity: String?
        /// What an update of the row sets the column to.
        public var onUpdate: String?
        public var isInvisible: Bool?
        /// The type, and NOT NULL, of a column that `TableDetail` leaves out:
        /// on SQLite `PRAGMA table_info` has no generated ones
        /// (https://www.sqlite.org/pragma.html#pragma_table_info). It is not
        /// written to the JSON.
        public var declared: String?
        /// The type with its length, precision and scale, or with its schema,
        /// where the declared type of `TableDetail` leaves that out, as on SQL
        /// Server. Only the rules a pass stores have it, from
        /// `ColumnTypeReading`. Nil where nothing is left out, and in the
        /// rules of an earlier version of the app.
        public var exactType: String?
        public var unknown: [String]?

        public init(name: String) { self.name = name }

        /// Whether there is anything to tell beyond the name.
        public var isPlain: Bool { self == Column(name: name) }

        enum CodingKeys: String, CodingKey {
            case name, collation, comment, expression, generation, identity, unknown
            case onUpdate = "on_update", isInvisible = "invisible", exactType = "exact_type"
        }
    }

    public struct Constraint: Codable, Sendable, Hashable {
        public enum Kind: String, Codable, Sendable, CaseIterable {
            case primaryKey = "primary_key", unique, check, exclusion
        }

        public var name: String?
        public let kind: Kind
        public var columns: [String]?
        /// The condition of a check, or the whole constraint on an engine
        /// that writes it out.
        public var definition: String?
        /// Nil when the engine enforces every constraint of this kind.
        public var isEnforced: Bool?
        /// False when existing rows were not checked.
        public var isValidated: Bool?
        public var unknown: [String]?

        public init(name: String?, kind: Kind, columns: [String]? = nil, definition: String? = nil) {
            self.name = name
            self.kind = kind
            self.columns = columns
            self.definition = definition
        }

        enum CodingKeys: String, CodingKey {
            case name, kind, columns, definition, unknown
            case isEnforced = "enforced", isValidated = "validated"
        }
    }

    public struct Index: Codable, Sendable, Hashable {
        /// One key of the index, a column or an expression.
        public struct Part: Codable, Sendable, Hashable {
            /// The column's name, or the expression.
            public let text: String
            public var isExpression: Bool?
            /// Sort order, collation, operator class or prefix length, when
            /// it is not the usual one.
            public var options: String?

            public init(_ text: String, isExpression: Bool = false, options: String? = nil) {
                self.text = text
                self.isExpression = isExpression ? true : nil
                self.options = options
            }

            enum CodingKeys: String, CodingKey {
                case text, options
                case isExpression = "expression"
            }
        }

        public var name: String
        public var method: String?
        public let isUnique: Bool
        public var parts: [Part]
        public var included: [String]?
        public var filter: String?
        /// What else its definition says, in the words of the engine, such as
        /// `NULLS NOT DISTINCT`.
        public var properties: [String]?
        /// False for an index the server keeps and does not use.
        public var isValid: Bool?
        public var unknown: [String]?

        public init(name: String, method: String?, isUnique: Bool, parts: [Part] = []) {
            self.name = name
            self.method = method
            self.isUnique = isUnique
            self.parts = parts
        }

        enum CodingKeys: String, CodingKey {
            case name, method, parts, included, filter, properties, unknown
            case isUnique = "unique", isValid = "valid"
        }
    }

    public struct ForeignKey: Codable, Sendable, Hashable {
        public var name: String?
        public var columns: [String]
        public var referencedSchema: String?
        /// Nil when the account may not see the table.
        public var referencedTable: String?
        public var referencedColumns: [String]
        public var onDelete: String?
        public var onUpdate: String?
        /// Nil when it depends on the connection, as on SQLite.
        public var isEnforced: Bool?
        public var isValidated: Bool?
        /// What the server did not give, in the words of the JSON. Each of
        /// these exists for every key, so nil says it.
        public var missing: [String] {
            [
                referencedTable == nil ? "referenced_table" : nil,
                onDelete == nil ? "on_delete" : nil, onUpdate == nil ? "on_update" : nil,
            ].compactMap { $0 }
        }
        /// `missing` for a reader of the JSON, see
        /// `TableRules.namingWhatKeysLack`. Nil in what is stored.
        public var unknown: [String]?

        public init(columns: [String], referencedColumns: [String]) {
            self.columns = columns
            self.referencedColumns = referencedColumns
        }

        public init(_ key: ForeignKeyConstraint) {
            name = key.name
            columns = key.pairs.map(\.column)
            referencedSchema = key.target.database
            referencedTable = key.isTargetKnown ? key.target.name : nil
            referencedColumns = key.pairs.compactMap(\.referencedColumn)
            let only = key.onDeleteColumns.map { " (\($0.joined(separator: ", ")))" } ?? ""
            onDelete = key.onDelete.map { $0.rawValue + only }
            onUpdate = key.onUpdate?.rawValue
            isEnforced = key.isEnforced
            isValidated = key.isValidated
        }

        enum CodingKeys: String, CodingKey {
            case name, columns
            case referencedSchema = "referenced_database", referencedTable = "referenced_table"
            case referencedColumns = "referenced_columns"
            case onDelete = "on_delete", onUpdate = "on_update", isEnforced = "enforced", isValidated = "validated"
            case unknown
        }
    }

    /// What sort of table SQL Server has under a name, where that decides what
    /// can be done with it. A new case has to raise `SchemaFile.version`: a
    /// version of the app that does not know it cannot read the rules of the
    /// table.
    public enum TableKind: String, Codable, Sendable, CaseIterable {
        case ordinary
        /// The server keeps the earlier rows of another table in it. It can
        /// have no constraint
        /// (https://learn.microsoft.com/en-us/sql/relational-databases/tables/temporal-table-considerations-and-limitations).
        case history
        /// Its rows are somewhere else, and only its columns are declared
        /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-external-table-transact-sql).
        case external
        case memoryOptimized = "memory_optimized"
    }

    /// Columns that have more to tell than `TableDetail` holds.
    public var columns: [Column]
    public var constraints: [Constraint]
    public var indexes: [Index]
    public var foreignKeys: [ForeignKey]
    /// The query of a view.
    public var viewText: String?
    /// The release of the server that wrote `viewText`, such as `16`, `8.4` or
    /// `11.8`, where a server writes it in its own words: two releases can
    /// write one view differently. It stands beside the text because a pass
    /// reads the rules in parts, and one that ends early leaves texts of two
    /// releases. It says nothing about the view, so it is no difference. Nil
    /// on SQL Server and SQLite, which keep the text as it was typed, where
    /// the release is not known, and in the rules of an earlier version of
    /// the app.
    public var viewRelease: String?
    /// What the table or view as a whole is declared with and decides which
    /// rows it takes or shows, in the words of the engine: `STRICT`,
    /// `ROW LEVEL SECURITY`, `WITH CASCADED CHECK OPTION`. In one order, so
    /// equal options are equal lists.
    public var options: [String]?
    /// Nil for a view, on the engines other than SQL Server, and in the rules
    /// of an earlier version of the app, which did not read it. It is no
    /// difference, and so not one of the `options`: with those, every table
    /// would look changed when it is read for the first time.
    public var tableKind: TableKind?
    /// The names of constraints and indexes that the server chose. Nil when
    /// it does not say. It is not written to the JSON.
    public var systemNames: Set<String>?
    /// The collation of columns that name none, where a table has one of its
    /// own, as on MySQL and MariaDB.
    public var collation: String?
    /// The comment of the table or view itself. Empty where there is none,
    /// also on an engine that has no such comments: nil that `unknown` does not
    /// name is of rules that an earlier version of the app stored, which did
    /// not read it.
    public var comment: String?
    /// `checks` where the server gave the other constraints, as MariaDB does
    /// to an account with rights on single tables. Rules stored by an earlier
    /// version of the app have `constraints` there. `indexes`, `constraints`
    /// and `foreign_keys` where the account may read only some of the columns
    /// and the server leaves out what has another one: those that are listed
    /// are not all.
    public var unknown: [String]?
    /// True where `unknown` names parts that nobody asked for, since the
    /// reading had no more `TableLooks`, and nil otherwise. It says nothing
    /// about the table, so it is no difference.
    public var isBeyondLooks: Bool?

    /// False when the table can have a check that is not in `constraints`.
    public var hasEveryCheck: Bool { Set(unknown ?? []).isDisjoint(with: ["constraints", "checks"]) }

    /// Adds `parts` to `unknown`, each once.
    public mutating func leaveOpen(_ parts: [String]) {
        let known = unknown ?? []
        unknown = known + parts.filter { !known.contains($0) }
    }

    public init(
        columns: [Column] = [], constraints: [Constraint] = [], indexes: [Index] = [], foreignKeys: [ForeignKey] = [],
        viewText: String? = nil, unknown: [String]? = nil
    ) {
        self.columns = columns
        self.constraints = constraints
        self.indexes = indexes
        self.foreignKeys = foreignKeys
        self.viewText = viewText
        self.unknown = unknown
    }

    /// The keys in one order, so equal rules are equal text.
    public func json() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }

    /// Nil for a text of another shape.
    public init?(json: String) {
        guard let rules = try? JSONDecoder().decode(TableRules.self, from: Data(json.utf8)) else { return nil }
        self = rules
    }

    enum CodingKeys: String, CodingKey {
        case columns, constraints, indexes, options, collation, comment, unknown
        case foreignKeys = "foreign_keys", viewText = "view_text", viewRelease = "view_release", tableKind = "table_kind"
        case isBeyondLooks = "beyond_looks"
    }
}

/// An introspector that can read `TableRules`. One that cannot leaves them
/// as not read.
public protocol TableRulesReading: Introspector {
    /// The rules of `refs`, all but their foreign keys, in a few queries
    /// whatever their number. A table that is gone is left out.
    func rulesWithoutKeys(of refs: [TableRef]) async throws -> [TableRef: TableRules]

    /// The same for a part of a reading. Only an engine that has to ask for
    /// some tables one by one takes from `looks`.
    func rulesWithoutKeys(of refs: [TableRef], looks: TableLooks) async throws -> [TableRef: TableRules]

    /// What the indexes of one table have, by their names, that
    /// `rulesWithoutKeys` leaves out because it would slow the read of a
    /// whole catalog. Nil when the answer is not understood.
    func indexProperties(of table: TableRef) async throws -> [String: [String]]?

    /// What the foreign keys of one table have, by their names, that
    /// `ForeignKeyConstraint` leaves out and that goes with a key when it is
    /// dropped, such as a comment. Nil when the answer is not understood.
    func foreignKeyProperties(of table: TableRef) async throws -> [String: [String]]?

    /// What uses `columns`, which are all columns of the table. `rules` are
    /// those of `rulesWithoutKeys`, for a server that keeps no list of it.
    /// Nil when it is not known.
    func columnDependents(of table: TableRef, columns: [String], rules: TableRules?) async throws -> [ColumnDependent]?
}

/// An introspector whose `TableDetail.declaredType` is less than the type.
/// The schema history compares tables by that shorter form, so it takes the
/// whole one with the rules.
public protocol ColumnTypeReading: Sendable {
    /// Every column of `refs`, tables and views, in the order of the table and
    /// with nothing but `exactType`. A table that is gone is left out.
    func columnTypes(of refs: [TableRef]) async throws -> [TableRef: [TableRules.Column]]
}

public extension TableRulesReading {
    func rulesWithoutKeys(of refs: [TableRef], looks: TableLooks) async throws -> [TableRef: TableRules] {
        try await rulesWithoutKeys(of: refs)
    }

    func indexProperties(of table: TableRef) async throws -> [String: [String]]? { [:] }

    func foreignKeyProperties(of table: TableRef) async throws -> [String: [String]]? { [:] }

    func columnDependents(of table: TableRef, columns: [String], rules: TableRules?) async throws -> [ColumnDependent]? {
        guard let rules, rules.hasEveryCheck else { return nil }
        return rules.dependents(of: columns)
    }

    /// - Parameter looks: those of the whole reading, where `refs` are a part
    ///   of it.
    func tableRules(_ refs: [TableRef], looks: TableLooks = TableLooks()) async throws -> [TableRef: TableRules] {
        guard !refs.isEmpty else { return [:] }
        // The keys first: a table dropped between the two reads is then left
        // out by the second one. Read the other way round, it would stay as a
        // table without keys, which the schema history records as a change.
        let keys = Dictionary(grouping: try await foreignKeyConstraints(.from(refs)), by: \.source.name.spelledOut)
        try Task.checkCancellation()
        var rules = try await rulesWithoutKeys(of: refs, looks: looks)
        for ref in rules.keys {
            // A ref without a database means the current one, which the key
            // names.
            let own = (keys[ref.name.spelledOut] ?? []).filter { key in
                ref.database == nil || key.source.database?.spelledOut == ref.database?.spelledOut
            }
            // A key without all of its columns would be read as another one.
            rules[ref]?.foreignKeys = own.filter(\.isWhole).map(TableRules.ForeignKey.init)
            if own.contains(where: { !$0.isWhole }) { rules[ref]?.leaveOpen(["foreign_keys"]) }
        }
        return rules
    }
}
