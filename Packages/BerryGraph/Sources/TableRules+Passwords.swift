import BerryCore
import BerryDriverKit
import Foundation

extension TableRules {
    /// The rules with the passwords in their SQL masked, as in the query
    /// history. The query of a view can hold a connection string, as with
    /// `dblink` or OPENROWSET, and what is stored also reaches the assistant
    /// and MCP clients.
    func withoutPasswords() -> TableRules {
        // The engine is not known here. Without one the text is read in every
        // way an engine could, so nothing is missed.
        func masked(_ text: String) -> String { SQLSecretRedactor.redact(text, driver: nil) }
        // A comment is plain words that can also quote SQL, so it is read as
        // both.
        func maskedWords(_ text: String) -> String { masked(SQLSecretRedactor.redact(prose: text)) }
        var rules = self
        rules.viewText = viewText.map(masked)
        rules.comment = comment.map(maskedWords)
        // Those of a virtual table are the arguments of its module.
        rules.options = options.map { $0.map(masked) }
        for place in rules.columns.indices {
            rules.columns[place].expression = rules.columns[place].expression.map(masked)
            rules.columns[place].comment = rules.columns[place].comment.map(maskedWords)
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

    /// Whether `text` is not given as it is: `keptBack` stands for the whole of
    /// it, and `SQLSecretRedactor.mask` for a password in it. Neither is a
    /// value, so whatever writes SQL from a definition, or compares a default,
    /// asks here first.
    package static func isKeptBack(_ text: String?) -> Bool {
        text == keptBack || text?.contains(SQLSecretRedactor.mask) == true
    }

    /// Whether what is given of two defaults tells if they differ. Two with
    /// only their passwords masked are compared by the rest, and two that are
    /// kept back as a whole have the same nothing to show. A known text beside
    /// either says nothing.
    static func areComparable(_ one: String?, _ other: String?) -> Bool {
        isKeptBack(one) == isKeptBack(other) && (one == keptBack) == (other == keptBack)
    }

    /// The same as `isKeptBack` of SQL that was put together from such texts.
    static func hasKeptBack(in sql: String, on engine: SchemaSnapshot.Engine) -> Bool {
        if isKeptBack(sql) { return true }
        guard sql.contains("kept back") else { return false }
        let words = engine.tokens(in: sql).map(\.text)
        return words.indices.dropLast(3).contains { words[$0..<($0 + 4)].elementsEqual(["(", "kept", "back", ")"]) }
    }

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

    /// Nil also for an empty one: to a reader outside, a fact that is not there
    /// does not exist.
    private var writtenComment: String? { comment.flatMap { $0.isEmpty ? nil : $0 } }

    /// The rules without the comments, those of indexes included, that are about
    /// secrets.
    public var withoutSecretComments: TableRules {
        var rules = given { $1 == .comment && ValueMask.isAboutSecrets($0) ? Self.keptBack : $0 }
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
    /// does not read as one of all rows.
    public var withoutTexts: TableRules {
        given { text, kind in
            let isGiven = switch kind {
            case .comment, .query, .expression, .condition: false
            case .key: Self.isPlain(text)
            // The arguments of the module of a virtual table on SQLite.
            case .option: !text.uppercased().hasPrefix("USING")
            case .property: !Self.holdsText(property: text)
            }
            return isGiven ? text : Self.keptBack
        }
    }

    /// What a text of the rules is.
    private enum TextKind { case comment, query, expression, condition, key, option, property }

    /// Every fact that a reader outside the app gets, the assistant and MCP
    /// clients alike. What the store keeps for the app alone is not here. A
    /// fact that is added later is left out until it is named here, and in the
    /// output schema of `berrydb_get_schema`.
    ///
    /// - Parameter shown: what is given for a text.
    private func given(_ shown: (_ text: String, _ kind: TextKind) -> String) -> TableRules {
        var rules = TableRules(viewText: viewText.map { shown($0, .query) }, unknown: unknown)
        rules.collation = collation
        rules.comment = writtenComment.map { shown($0, .comment) }
        rules.options = options.map { $0.map { shown($0, .option) } }
        rules.foreignKeys = foreignKeys.map { key in
            var given = ForeignKey(columns: key.columns, referencedColumns: key.referencedColumns)
            given.name = key.name
            given.referencedSchema = key.referencedSchema
            given.referencedTable = key.referencedTable
            given.onDelete = key.onDelete
            given.onUpdate = key.onUpdate
            given.isEnforced = key.isEnforced
            given.isValidated = key.isValidated
            given.unknown = key.unknown
            return given
        }
        rules.columns = columns.map { column in
            var given = Column(name: column.name)
            given.collation = column.collation
            given.comment = column.comment.map { shown($0, .comment) }
            given.expression = column.expression.map { shown($0, .expression) }
            given.generation = column.generation
            given.identity = column.identity
            // CURRENT_TIMESTAMP is all that MySQL and MariaDB take here
            // (https://dev.mysql.com/doc/refman/8.4/en/timestamp-initialization.html).
            given.onUpdate = column.onUpdate
            given.isInvisible = column.isInvisible
            given.exactType = column.exactType
            given.unknown = column.unknown
            return given
        }
        rules.constraints = constraints.map { constraint in
            let isKey = constraint.kind == .primaryKey || constraint.kind == .unique
            var given = Constraint(
                name: constraint.name, kind: constraint.kind, columns: constraint.columns,
                definition: constraint.definition.map { shown($0, isKey ? .key : .condition) }
            )
            given.isEnforced = constraint.isEnforced
            given.isValidated = constraint.isValidated
            given.unknown = constraint.unknown
            return given
        }
        rules.indexes = indexes.map { index in
            var given = Index(name: index.name, method: index.method, isUnique: index.isUnique)
            given.parts = index.parts.map { part in
                let isExpression = part.isExpression == true
                return Index.Part(isExpression ? shown(part.text, .expression) : part.text, isExpression: isExpression, options: part.options)
            }
            given.included = index.included
            given.filter = index.filter.map { shown($0, .condition) }
            given.properties = index.properties.map { $0.map { shown($0, .property) } }
            given.isValid = index.isValid
            given.unknown = index.unknown
            return given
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

extension TableRules.Column {
    /// The comment, or nil for one that is kept back.
    var givenComment: String? { TableRules.isKeptBack(comment) ? nil : comment }
}

extension TableRules.Index {
    /// Whether a condition, an expression or a property of it is kept back.
    var isKeptBack: Bool {
        TableRules.isKeptBack(filter) || parts.contains { TableRules.isKeptBack($0.text) }
            || SchemaScriptSpelling.written(properties).contains { TableRules.isKeptBack($0) }
    }
}

extension SchemaDefinition.Column {
    /// Whether there is a default that is not known here.
    package var isDefaultKeptBack: Bool { TableRules.isKeptBack(defaultValue) }

    /// Whether there is none. DEFAULT NULL says the same.
    var hasNoDefault: Bool { defaultValue == nil || isDefault("NULL") }

    /// The default, or nil also for one that is kept back.
    var givenDefault: String? { isDefaultKeptBack ? nil : defaultValue }

    func withoutPasswords() -> Self { replacingDefault { SQLSecretRedactor.redact($0, driver: nil) } }

    /// For a reader outside the app. Nothing in `'x7Kq'` says that it is a
    /// password, but the name of a column such as `smtp_password` does, and
    /// then the whole default is kept back. An empty text and NULL are given:
    /// they say that there is no secret. So are a default that only makes a
    /// value, as `gen_random_uuid()`, `now()` or the next number of a
    /// sequence, and the yes or no of `password_expired`.
    ///
    /// - Parameter givingNumbers: whether a number is given too, as in
    ///   `password_days int DEFAULT 90`. Only for a reader that may see the
    ///   default of a `pin int`, which nothing tells from that one.
    public func withoutSecrets(givingNumbers: Bool = false) -> Self {
        let holdsNone = hasEmptyDefault || hasGeneratedDefault || hasTruthAsDefault || givingNumbers && hasNumberAsDefault
        guard ValueMask.isAboutSecrets(name), !holdsNone else { return withoutPasswords() }
        return replacingDefault { _ in TableRules.keptBack }
    }

    /// As the engines write it: `''::text`, `(N'')`, `NULL`, or nothing at all
    /// on MySQL.
    private var hasEmptyDefault: Bool {
        defaultValue?.isEmpty == true || isDefault("N?''|NULL")
    }

    private var hasGeneratedDefault: Bool {
        guard let value = defaultValue else { return false }
        if Self.timeTypes.contains(baseType), ValueGenerators.makeTime(value) { return true }
        // No text is written with these around it by chance.
        let isSQL = !mayHaveUnquotedText || value.hasPrefix("(") || value.contains("::")
        return isSQL && ValueGenerators.make(value)
    }

    /// TRUE and FALSE, and whatever a column of yes and no has for a default,
    /// as long as no other text is in it.
    private var hasTruthAsDefault: Bool {
        if isDefault("TRUE|FALSE") { return !mayHaveUnquotedText }
        // What BOOLEAN is on MySQL and MariaDB. It takes other numbers too.
        if type.lowercased() == "tinyint(1)" { return isDefault("'?[01]'?") }
        guard ["boolean", "bool", "bit", "bit(1)"].contains(type.lowercased()), let value = defaultValue else { return false }
        return CatalogToken.all(in: value).allSatisfy { token in
            switch token.kind {
            case .string: ["", "0", "1", "t", "f", "true", "false", "y", "n", "yes", "no", "on", "off"].contains(token.name.lowercased())
            // `'0'::"bit"` on PostgreSQL, `CONVERT([bit],(0))` on SQL Server.
            case .quotedName: token.name == "bit"
            // SQLite takes any other word for a text, and stores any number
            // in a column of yes and no.
            case .word: ["0", "1", "true", "false", "null", "not", "b", "n", "bit", "boolean", "convert"].contains(token.text.lowercased())
            case .symbol: "(),:".contains(token.text)
            case .comment: false
            }
        }
    }

    /// MySQL gives a text without its quotes, so `now()` or `false` can be one
    /// in a column of these types. The other types for texts take only an
    /// expression there
    /// (https://dev.mysql.com/doc/refman/8.4/en/data-type-defaults.html).
    private var mayHaveUnquotedText: Bool { ["char", "varchar", "binary", "varbinary", "enum", "set"].contains(baseType) }

    /// The type without its length and what else follows.
    private var baseType: String { CatalogToken.all(in: type.lowercased()).first?.text ?? "" }

    /// MySQL also gives the text `'1234'` without its quotes, so the type has
    /// to be one of numbers.
    private var hasNumberAsDefault: Bool {
        Self.numberTypes.contains(baseType) && isDefault("'?[-+]?[0-9]+([.][0-9]*)?'?")
    }

    /// Whether the default is `literal`, a regular expression, and nothing
    /// else but parentheses and a cast around it.
    private func isDefault(_ literal: String) -> Bool {
        defaultValue?.range(
            of: #"\A[\s(]*("# + literal + #")[\s)]*(::[\w\s.,()\[\]]+)?\z"#, options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static let timeTypes: Set<String> = [
        "date", "time", "timetz", "datetime", "datetime2", "smalldatetime", "datetimeoffset", "timestamp", "timestamptz",
    ]

    private static let numberTypes: Set<String> = [
        "tinyint", "smallint", "mediumint", "int", "integer", "bigint", "int2", "int4", "int8", "smallserial", "serial", "bigserial",
        "decimal", "numeric", "real", "float", "float4", "float8", "double", "money", "smallmoney",
    ]

    func replacingDefault(_ replace: (String) -> String) -> Self {
        Self(name: name, type: type, nullable: nullable, defaultValue: defaultValue.map(replace), primaryKey: primaryKey)
    }
}
