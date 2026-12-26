import BerryCore
import BerryDriverKit

extension TableRules {
    /// The rules with the passwords in their SQL masked, as in the query
    /// history. The query of a view can hold a connection string, as with
    /// `dblink` or OPENROWSET, and what is stored also reaches the assistant
    /// and MCP clients.
    func withoutPasswords() -> TableRules {
        // The engine is not known here. Without one the text is read in every
        // way an engine could, so nothing is missed.
        func masked(_ text: String) -> String { SQLSecretRedactor.redact(text, driver: nil) }
        var rules = self
        rules.viewText = viewText.map(masked)
        // Those of a virtual table are the arguments of its module.
        rules.options = options.map { $0.map(masked) }
        for place in rules.columns.indices {
            rules.columns[place].expression = rules.columns[place].expression.map(masked)
            // A comment is plain words that can also quote SQL, so it is read
            // as both.
            rules.columns[place].comment = rules.columns[place].comment.map { masked(SQLSecretRedactor.redact(prose: $0)) }
        }
        for place in rules.constraints.indices {
            rules.constraints[place].definition = rules.constraints[place].definition.map(masked)
        }
        for place in rules.indexes.indices {
            rules.indexes[place].filter = rules.indexes[place].filter.map(masked)
            rules.indexes[place].properties = rules.indexes[place].properties?.map(masked)
            rules.indexes[place].parts = rules.indexes[place].parts.map { part in
                guard part.isExpression == true else { return part }
                return Index.Part(masked(part.text), isExpression: true, options: part.options)
            }
        }
        return rules
    }
}

/// What programs outside the app get of the rules.
extension TableRules {
    /// In the place of a text that is not given.
    public static let keptBack = "(kept back)"

    /// The rules with what the server did not give of a foreign key named in
    /// `unknown`, as everywhere else in them.
    public var namingWhatKeysLack: TableRules {
        var rules = self
        for place in rules.foreignKeys.indices {
            let missing = rules.foreignKeys[place].missing
            rules.foreignKeys[place].unknown = missing.isEmpty ? nil : missing
        }
        return rules
    }

    /// The rules without comments, those of indexes included, that may hold a
    /// password. The store masks passwords in SQL, and nothing marks them in
    /// plain words.
    public var withoutSecretComments: TableRules {
        var rules = self
        for place in rules.columns.indices {
            guard let comment = rules.columns[place].comment, ValueMask.isAboutSecrets(comment) else { continue }
            rules.columns[place].comment = Self.keptBack
        }
        for place in rules.indexes.indices where rules.indexes[place].properties?.contains(where: { ValueMask.isAboutSecrets($0) }) == true {
            rules.indexes[place].properties = [Self.keptBack]
        }
        return rules
    }

    /// Whether the text of a primary key or unique constraint has nothing but
    /// names and words of SQL in it, such as `UNIQUE (a) DEFERRABLE`. SQLite
    /// keeps the text as it was typed, also a comment in it.
    static func isPlain(_ definition: String) -> Bool {
        CatalogToken.all(in: definition).allSatisfy { $0.kind != .comment && $0.kind != .string }
    }

    /// Whether an entry of `Index.properties` has a quoted text, such as that
    /// of COMMENT.
    static func holdsText(property: String) -> Bool { property.contains("'") }

    /// The rules without the texts that their author wrote and that can hold
    /// values: comments, checks, expressions, conditions and the query of a
    /// view. `keptBack` stands for each, so that an index with a condition
    /// does not read as one of all rows. Put together from what may be given,
    /// so a fact that is added later is left out until it is named here.
    public var withoutTexts: TableRules {
        func kept(_ text: String?) -> String? { text.map { _ in Self.keptBack } }
        var rules = TableRules(viewText: kept(viewText), unknown: unknown)
        rules.collation = collation
        // The arguments of the module of a virtual table on SQLite.
        rules.options = options.map { $0.map { $0.uppercased().hasPrefix("USING") ? Self.keptBack : $0 } }
        rules.foreignKeys = foreignKeys
        rules.columns = columns.map { column in
            var shown = Column(name: column.name)
            shown.collation = column.collation
            shown.comment = kept(column.comment)
            shown.expression = kept(column.expression)
            shown.generation = column.generation
            shown.identity = column.identity
            // CURRENT_TIMESTAMP is all that MySQL and MariaDB take here
            // (https://dev.mysql.com/doc/refman/8.4/en/timestamp-initialization.html).
            shown.onUpdate = column.onUpdate
            shown.isInvisible = column.isInvisible
            shown.unknown = column.unknown
            return shown
        }
        rules.constraints = constraints.map { constraint in
            let isKey = constraint.kind == .primaryKey || constraint.kind == .unique
            let isGiven = isKey && constraint.definition.map(Self.isPlain) == true
            var shown = Constraint(
                name: constraint.name, kind: constraint.kind, columns: constraint.columns,
                definition: isGiven ? constraint.definition : kept(constraint.definition)
            )
            shown.isEnforced = constraint.isEnforced
            shown.isValidated = constraint.isValidated
            shown.unknown = constraint.unknown
            return shown
        }
        rules.indexes = indexes.map { index in
            var shown = Index(name: index.name, method: index.method, isUnique: index.isUnique)
            shown.parts = index.parts.map { part in
                part.isExpression == true ? Index.Part(Self.keptBack, isExpression: true, options: part.options) : part
            }
            shown.included = index.included
            shown.filter = kept(index.filter)
            shown.properties = index.properties.map { $0.map { Self.holdsText(property: $0) ? Self.keptBack : $0 } }
            shown.isValid = index.isValid
            shown.unknown = index.unknown
            return shown
        }
        return rules
    }
}

extension GraphReader.ChangeEntry {
    /// The entry with the defaults of its columns as
    /// `SchemaDefinition.Column.withoutSecrets` gives them, for a reader
    /// outside the app. A default is stored as the server gives it, since a
    /// masked one would read as a change of its table; the rules were masked
    /// before they were stored.
    public func withoutSecrets() -> Self { replacing { $0.withoutSecrets() } }

    /// The entry with `TableRules.keptBack` for each default. That a default
    /// is there, was added or went is still told, and a change of nothing but
    /// its text shows as a change of the column.
    public func withoutDefaults() -> Self { replacing { $0.replacingDefault { _ in TableRules.keptBack } } }

    private func replacing(_ replace: (SchemaDefinition.Column) -> SchemaDefinition.Column) -> Self {
        guard let diff, diff.columnsChanged.contains(where: { $0.from.defaultValue != nil || $0.to.defaultValue != nil }) else {
            return self
        }
        let columns = diff.columnsChanged.map { change in
            SchemaDefinitionDiff.ColumnChange(
                name: change.name, from: replace(change.from), to: replace(change.to)
            )
        }
        let masked = SchemaDefinitionDiff(
            columnsAdded: diff.columnsAdded, columnsRemoved: diff.columnsRemoved, columnsChanged: columns,
            columnsReordered: diff.columnsReordered, indexesAdded: diff.indexesAdded,
            indexesRemoved: diff.indexesRemoved, indexesChanged: diff.indexesChanged
        )
        return Self(
            at: at, kind: kind, database: database, name: name, objectKind: objectKind, diff: masked,
            relation: relation, rules: rules
        )
    }
}

extension SchemaDefinition {
    func withoutPasswords() -> SchemaDefinition {
        SchemaDefinition(columns: columns.map { $0.withoutPasswords() }, indexes: indexes)
    }
}

extension SchemaDefinition.Column {
    func withoutPasswords() -> Self { replacingDefault { SQLSecretRedactor.redact($0, driver: nil) } }

    /// For a reader outside the app. Nothing in `'x7Kq'` says that it is a
    /// password, but the name of a column such as `smtp_password` does, and
    /// then the whole default is kept back.
    func withoutSecrets() -> Self {
        ValueMask.isAboutSecrets(name) ? replacingDefault { _ in TableRules.keptBack } : withoutPasswords()
    }

    func replacingDefault(_ replace: (String) -> String) -> Self {
        Self(name: name, type: type, nullable: nullable, defaultValue: defaultValue.map(replace), primaryKey: primaryKey)
    }
}
