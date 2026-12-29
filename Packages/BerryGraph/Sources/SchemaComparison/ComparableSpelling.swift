import BerryDriverKit
import BerryStore
import Foundation

/// Brings the definitions of one side to a spelling in which two databases
/// with the same schema read the same: without what the server or the version
/// adds, and under the names a confirmed rename gives. The name of a schema
/// that is called otherwise on the other side is left to `ComparablePair`,
/// which sees both.
///
/// Two texts are only made equal where the engine takes them for one. What is
/// left is reported, so a doubt ends in a difference and not in silence.
struct ComparableSpelling: Sendable, Equatable {
    let engine: SchemaSnapshot.Engine
    let ignored: Set<SchemaComparison.Ignorable>
    /// The schema whose counterpart has another name.
    var ownSchema: String?
    /// The tables and views in it, in lower case: a doubt about the case is
    /// better a difference than none.
    var ownObjects: Set<String> = []
    /// The database of this side, on SQL Server, where a query can name it:
    /// `shop.dbo.orders`. Nil when it is not known.
    var ownDatabase: String?
    /// The tables and views in a schema that has the name of the database, in
    /// lower case.
    var objectsInNamesake: Set<String> = []
    /// The collation of the text columns that name none, where that is said
    /// of the whole database and is another one on the other side.
    var defaultCollation: String?
    /// Whether this side tells a comment of any table or view itself. What an
    /// earlier version of the app read of a schema has none of them.
    var tellsTableComments = false
    /// The primary key of each table by its folded name, both under the names
    /// of the source.
    private(set) var primaryKeys: [String: [String]] = [:]
    /// The tables that go by another name here, with the name to use.
    private(set) var tables: [Table: String] = [:]
    /// The same without the schema, which a text need not name.
    private(set) var tableNames: [String: String] = [:]
    /// The columns that go by another name here, by the table.
    private(set) var columns: [Table: [String: String]] = [:]

    /// By its name on this side.
    struct Table: Sendable, Hashable {
        let schema: String?
        let name: String
    }

    /// - Parameter inTexts: false where a text with the name can mean another
    ///   table.
    mutating func rename(_ table: Table, to name: String, inTexts: Bool = true) {
        tables[table] = name
        if inTexts, tableNames[table.name] == nil { tableNames[table.name] = name }
    }

    mutating func rename(_ column: String, of table: Table, to name: String) { columns[table, default: [:]][column] = name }

    /// Behind the renames, whose names it takes.
    mutating func readPrimaryKeys(of objects: [SchemaSnapshot.Object]) {
        for object in objects {
            guard let key = object.rules?.constraints.first(where: { $0.kind == .primaryKey })?.columns else { continue }
            let names = columnNames(of: object.key)
            let name = table(schema: object.key.database, object.key.name)
            primaryKeys[engine.folded(name)] = key.map { names[$0] ?? $0 }
        }
    }

    /// What the rules of both sides tell better than their definitions.
    struct Covered {
        /// The primary key, which is a constraint there.
        var keys = false
        var indexes = false
        /// The columns whose default is not known on one side, by the names of
        /// `definedColumns(of:)`.
        var defaults: Set<String> = []
    }

    /// Without what `covered` names. Types and defaults are as the server
    /// wrote them where `ComparablePair` spells them.
    func definition(_ object: SchemaSnapshot.Object, without covered: Covered) -> SchemaDefinition? {
        guard let definition = object.definition else { return nil }
        let names = columnNames(of: object.key)
        let columns = definition.columns.map { column -> SchemaDefinition.Column in
            let name = names[column.name] ?? column.name
            return SchemaDefinition.Column(
                name: name, type: engine.columnType(column.type), nullable: column.nullable,
                defaultValue: covered.defaults.contains(name) ? nil : column.defaultValue,
                primaryKey: !covered.keys && column.primaryKey
            )
        }
        // The rules leave out what an engine has beyond them, as the XML,
        // spatial and JSON indexes of SQL Server. SQLite makes up the name of
        // an index that a key brought with it.
        let told: Set<String> = covered.indexes ? Set((object.rules?.indexes ?? []).map(\.name)) : []
        let left = definition.indexes.filter { index in
            !told.contains(index.name) && !(covered.indexes && index.name.hasPrefix("sqlite_autoindex_"))
        }
        let indexes: [SchemaDefinition.Index] = left.map { index in
            SchemaDefinition.Index(name: index.name, unique: index.unique, columns: index.columns.map { names[$0] ?? $0 })
        }
        return SchemaDefinition(columns: columns, indexes: indexes)
    }

    /// By the names they are compared under.
    func definedColumns(of object: SchemaSnapshot.Object) -> [String: SchemaDefinition.Column] {
        let names = columnNames(of: object.key)
        let columns = (object.definition?.columns ?? []).map { (names[$0.name] ?? $0.name, $0) }
        return Dictionary(columns, uniquingKeysWith: { first, _ in first })
    }

    /// Those that the server did not give, by the names of `definedColumns(of:)`.
    func unreadDefaults(of object: SchemaSnapshot.Object) -> Set<String> {
        let names = columnNames(of: object.key)
        let columns = (object.rules?.columns ?? []).filter { $0.unknown?.contains("default") == true }
        return Set(columns.map { names[$0.name] ?? $0.name })
    }

    /// Whether a default is read as SQL. On MySQL it is a text or an
    /// expression in parentheses (`ColumnInfo.exactDefault`), and those tell
    /// the two apart. Its expressions cannot name a schema: a function of the
    /// user is not allowed there
    /// (https://dev.mysql.com/doc/refman/8.4/en/data-type-defaults.html).
    var defaultsAreSQL: Bool { engine != .mysql }

    /// Whether a word in a default can be the name of a column or a table.
    /// SQLite takes one there, bare or in double quotes, for a text
    /// (https://www.sqlite.org/quirks.html).
    var defaultsHaveNames: Bool { engine != .sqlite }

    /// Whether the type of a column can name a schema.
    var typesHaveSchemas: Bool { engine == .postgres || engine == .sqlserver }

    /// Whether a collation is an object of a schema.
    var collationsHaveSchemas: Bool { engine == .postgres }

    /// Whether the comment of `object` itself is known, or that the server
    /// did not give it. For an object that is not on this side the side
    /// answers.
    func tellsComment(of object: SchemaSnapshot.Object?) -> Bool {
        object?.rules.map { !$0.isWithoutCommentFact } ?? tellsTableComments
    }

    /// Its conditions, expressions and query are as the server wrote them;
    /// `ComparablePair` spells them, and decides about the comment.
    func rules(_ object: SchemaSnapshot.Object) -> TableRules? {
        guard var rules = object.rules else { return nil }
        let names = columnNames(of: object.key)
        func renamed(_ name: String) -> String { names[name] ?? name }
        rules.columns = columnRules(of: object, rules, names)
        rules.collation = nil
        for place in rules.constraints.indices {
            let constraint = rules.constraints[place]
            rules.constraints[place].columns = constraint.columns.map { $0.map(renamed) }
        }
        for place in rules.indexes.indices {
            let index = rules.indexes[place]
            rules.indexes[place].included = index.included.map { $0.map(renamed) }
            let properties = (index.properties ?? []).filter(Self.comparedProperties.contains)
            rules.indexes[place].properties = properties.isEmpty ? nil : properties
            rules.indexes[place].parts = index.parts.map { part in
                guard part.isExpression != true else { return part }
                return TableRules.Index.Part(renamed(part.text), options: part.options)
            }
        }
        for place in rules.foreignKeys.indices {
            let key = rules.foreignKeys[place]
            let target = SchemaObjectKey(database: key.referencedSchema, name: key.referencedTable ?? "", kind: "table")
            let targetNames = columnNames(of: target)
            rules.foreignKeys[place].columns = key.columns.map(renamed)
            rules.foreignKeys[place].referencedColumns = key.referencedColumns.map { targetNames[$0] ?? $0 }
            rules.foreignKeys[place].referencedTable = key.referencedTable.map { table(schema: key.referencedSchema, $0) }
            if key.referencedSchema == ownSchema { rules.foreignKeys[place].referencedSchema = nil }
        }
        return rules
    }

    /// What decides which rows a table takes. The others of an index say how
    /// it is stored or used.
    private static let comparedProperties: Set<String> = ["NULLS NOT DISTINCT", "IGNORE_DUP_KEY = ON"]

    /// The name of a table under which it has its counterpart.
    func table(schema: String?, _ name: String) -> String {
        tables[Table(schema: schema, name: name)] ?? name
    }

    func columnNames(of table: SchemaObjectKey) -> [String: String] {
        columns[Table(schema: table.database, name: table.name)] ?? [:]
    }

    // MARK: - Columns

    private func columnRules(
        of object: SchemaSnapshot.Object, _ rules: TableRules, _ names: [String: String]
    ) -> [TableRules.Column] {
        var known = rules.columns
        // Where a table or its database has a collation, the columns name
        // theirs only when it is another one. Two tables with different
        // collations would then have the same columns.
        let isTable = object.key.kind == SchemaObjectKind.table.rawValue
        if let collation = rules.collation ?? (isTable ? defaultCollation : nil), let definition = object.definition {
            let listed = Set(known.map(\.name))
            for column in definition.columns where !listed.contains(column.name) && Self.holdsText(column.type) {
                known.append(TableRules.Column(name: column.name))
            }
            let texts = Set(definition.columns.filter { Self.holdsText($0.type) }.map(\.name))
            for place in known.indices where known[place].collation == nil && texts.contains(known[place].name) {
                known[place].collation = collation
            }
        }
        return known.map { column in
            var facts = TableRules.Column(name: names[column.name] ?? column.name)
            facts.collation = ignored.contains(.collation) ? nil : column.collation.map(Self.collation)
            facts.comment = ignored.contains(.comments) ? nil : column.comment
            facts.expression = column.expression
            facts.generation = column.generation
            facts.identity = column.identity
            facts.onUpdate = column.onUpdate
            facts.isInvisible = column.isInvisible
            facts.declared = column.declared.map(engine.columnType)
            facts.unknown = column.unknown
            return facts
        }
    }

    private static let textTypes = ["char", "varchar", "tinytext", "text", "mediumtext", "longtext", "enum", "set", "nchar", "nvarchar", "ntext", "sysname"]

    /// Of MySQL, MariaDB and SQL Server, where a table or its database has a
    /// collation. A type of the user, which has a schema in front, can be one
    /// of text.
    private static func holdsText(_ type: String) -> Bool {
        type.contains(".") || textTypes.contains(String(type.lowercased().prefix { $0.isLetter }))
    }

    /// MySQL 8.0.30 and MariaDB 10.6 began to write `utf8mb3` where they
    /// wrote `utf8`
    /// (https://dev.mysql.com/doc/refman/8.4/en/charset-unicode-utf8mb3.html).
    private static func collation(_ name: String) -> String {
        name.hasPrefix("utf8_") ? "utf8mb3_\(name.dropFirst(5))" : name
    }

    func serverNames(of object: SchemaSnapshot.Object?) -> ServerNames {
        guard let object, let rules = object.rules else { return ServerNames() }
        return ServerNames(rules, of: object.key.name, engine: engine)
    }

    // MARK: - Texts

    private struct Token {
        let kind: CatalogToken.Kind
        let text: String
        /// Without its quotes.
        let name: String
        let space: String

        var isName: Bool { kind == .word || kind == .quotedName }
    }

    /// A default, a condition or an expression, without the parentheses
    /// around all of it, which SQL Server adds: `((0))`. A query keeps its
    /// comments unless they are ignored.
    ///
    /// - Parameter hasNames: false where no word is the name of a column or a
    ///   table.
    func spelled(_ sql: String, columns: [String: String] = [:], isQuery: Bool = false, hasNames: Bool = true) -> SpelledText {
        var words = tokens(of: sql).tokens
        if !isQuery || ignored.contains(.comments) { words = Self.withoutComments(words) }
        if !isQuery { while let inner = Self.unwrapped(words) { words = inner } }
        let isAlsoATable = namesATableLikeTheSchema(words)
        let pieces = words.indices.map { place -> SpelledText.Piece in
            let token = words[place]
            let own = reference(at: place, in: words, isAlsoATable: isAlsoATable)
            var text = token.text
            if hasNames, own == nil, token.isName, let name = renamed(token.name, columns: columns, isQuery: isQuery) { text = Self.quoted(name, like: token) }
            return SpelledText.Piece(kind: token.kind, text: text, space: token.space, reference: own)
        }
        return SpelledText(pieces: pieces, isQuery: isQuery)
    }

    /// A comment can be all that stands between two words: `id/**/FROM`.
    private static func withoutComments(_ tokens: [Token]) -> [Token] {
        var result: [Token] = []
        var isBehindComment = false
        for token in tokens {
            if token.kind == .comment {
                isBehindComment = true
                continue
            }
            let space = isBehindComment && token.space.isEmpty ? " " : token.space
            result.append(Token(kind: token.kind, text: token.text, name: token.name, space: space))
            isBehindComment = false
        }
        return result
    }

    /// Where brackets quote no names they are a subscript or the elements of
    /// an array, whose tokens count like all others.
    private func tokens(of sql: String) -> (tokens: [Token], rest: String) {
        var result: [Token] = []
        var end = sql.startIndex
        for token in CatalogToken.all(in: sql, readsBackslashes: engine.readsBackslashes) {
            let space = String(sql[end..<token.source.startIndex])
            end = token.source.endIndex
            guard token.source.first == "[", !bracketsQuoteNames else {
                result.append(Token(kind: token.kind, text: token.text, name: token.name, space: space))
                continue
            }
            let isClosed = token.source.count > 1 && token.source.last == "]"
            let inside = token.source.dropFirst().dropLast(isClosed ? 1 : 0)
            let inner = tokens(of: String(inside))
            result.append(Token(kind: .symbol, text: "[", name: "[", space: space))
            result += inner.tokens
            if isClosed { result.append(Token(kind: .symbol, text: "]", name: "]", space: inner.rest)) }
        }
        return (result, String(sql[end...]))
    }

    // MARK: - The own schema

    /// Whether the text calls something by the name of the schema that is not
    /// the schema: `billing.id` in `FROM billing.billing`, or an alias.
    private func namesATableLikeTheSchema(_ tokens: [Token]) -> Bool {
        guard ownSchema != nil else { return false }
        return tokens.indices.contains { place in
            let isQualifier = place + 1 < tokens.count && tokens[place + 1].text == "."
            return tokens[place].isName && !isQualifier && isOwnSchema(tokens[place].name)
        }
    }

    private func reference(at place: Int, in tokens: [Token], isAlsoATable: Bool) -> SpelledText.Reference? {
        if let database = databaseReference(at: place, in: tokens) { return database }
        guard let ownSchema else { return nil }
        let token = tokens[place]
        switch token.kind {
        case .word, .quotedName:
            // With an empty search path PostgreSQL writes an operator outside
            // of `pg_catalog` as `OPERATOR(app.=)`.
            let isOperator = engine == .postgres && place > 1 && tokens[place - 1].text == "("
                && tokens[place - 2].text.lowercased() == "operator"
            guard isOwnSchema(token.name), place + 2 < tokens.count, tokens[place + 1].text == ".",
                  isOperator || tokens[place + 2].isName else { return nil }
            let isInside = place > 0 && tokens[place - 1].text == "."
            // On the others only a schema stands in front of a table.
            if isInside, engine != .sqlserver { return nil }
            // Behind another database it is another schema.
            let isInOwnDatabase = place > 1 && databaseReference(at: place - 2, in: tokens) != nil
            if isInside, ownDatabase != nil, !isInOwnDatabase { return nil }
            var name = tokens[place + 2].name
            if isOperator { name = tokens[(place + 2)...].prefix { $0.text != ")" }.map(\.text).joined() }
            let before = tokens[..<place].suffix(2).map { $0.text.lowercased() }
            // `NEXT VALUE FOR app.numbers`, and MariaDB's `nextval(`app`.`numbers`)`.
            let isSequence = before.last == "for" || before == ["nextval", "("]
            let isObject = isSequence || ownObjects.contains(name.lowercased())
            let isCalled = place + 3 < tokens.count && tokens[place + 3].text == "("
            guard isOperator || isObject || isCalled || before == [":", ":"] || !isAlsoATable else { return nil }
            return SpelledText.Reference(
                name: "\(ownSchema).\(name)", isOwnObject: isObject, hasCounterpart: !isInside || isInOwnDatabase, rest: ""
            )
        case .string:
            // `nextval('app.orders_id_seq'::regclass)`
            // Literal, so that a quote that a combining mark follows is found.
            let quoted = ownSchema.replacingOccurrences(of: "\"", with: "\"\"", options: .literal)
                .replacingOccurrences(of: "'", with: "''", options: .literal)
            guard let prefix = ["'\(quoted).", "'\"\(quoted)\"."].first(where: { token.text.hasPrefix($0) }) else { return nil }
            let rest = token.text.dropFirst(prefix.count)
            let isCast = place + 3 < tokens.count && tokens[place + 1].text == ":" && tokens[place + 2].text == ":"
            let type = isCast ? tokens[place + 3].text.lowercased() : ""
            return SpelledText.Reference(
                name: "\(ownSchema).\(rest.dropLast())", isOwnObject: type == "regclass", hasCounterpart: type.hasPrefix("reg"),
                rest: "'\(rest)"
            )
        case .comment, .symbol: return nil
        }
    }

    /// The own database in front of a schema, or of two dots for the schema a
    /// user has by default. What stands in it has a counterpart in the
    /// database of the other side, so a query there that names this one reads
    /// something else.
    private func databaseReference(at place: Int, in tokens: [Token]) -> SpelledText.Reference? {
        guard let ownDatabase, place + 3 < tokens.count, tokens[place].isName, tokens[place + 1].text == "." else { return nil }
        guard place == 0 || tokens[place - 1].text != "." else { return nil }
        guard tokens[place].name.compare(ownDatabase, options: .caseInsensitive) == .orderedSame else { return nil }
        let isShort = tokens[place + 2].text == "."
        if isShort {
            guard tokens[place + 3].isName else { return nil }
        } else {
            guard place + 4 < tokens.count, tokens[place + 2].isName, tokens[place + 3].text == ".", tokens[place + 4].isName else { return nil }
            // `shop.orders.id` is a column where a schema is called `shop`.
            if objectsInNamesake.contains(tokens[place + 2].name.lowercased()) { return nil }
        }
        let rest = tokens[(place + 2)...].prefix(isShort ? 2 : 3).map(\.name).joined()
        return SpelledText.Reference(name: "\(ownDatabase).\(rest)", isOwnObject: true, hasCounterpart: true, rest: "")
    }

    /// The others can show what was typed, in whatever case.
    private func isOwnSchema(_ name: String) -> Bool {
        guard let ownSchema else { return false }
        guard engine != .postgres, engine != .sqlite else { return name == ownSchema }
        return name.compare(ownSchema, options: .caseInsensitive) == .orderedSame
    }

    /// On SQLite a check, an expression or the condition of an index has only
    /// the columns of its table. Any other word in double quotes is a text
    /// there (https://www.sqlite.org/quirks.html).
    private func renamed(_ name: String, columns: [String: String], isQuery: Bool) -> String? {
        if let column = columns[name] { return column }
        return engine == .sqlite && !isQuery ? nil : tableNames[name]
    }

    private static func quoted(_ name: String, like token: Token) -> String {
        guard token.kind == .quotedName, let open = token.text.first, let close = token.text.last else { return name }
        return "\(open)\(name.replacingOccurrences(of: String(close), with: "\(close)\(close)"))\(close)"
    }

    private static func unwrapped(_ tokens: [Token]) -> [Token]? {
        guard tokens.count > 2, tokens.first?.text == "(", tokens.last?.text == ")" else { return nil }
        var depth = 0
        for (place, token) in tokens.enumerated() where token.kind == .symbol {
            if token.text == "(" { depth += 1 }
            if token.text == ")" { depth -= 1 }
            if depth == 0 { return place == tokens.count - 1 ? Array(tokens.dropFirst().dropLast()) : nil }
        }
        return nil
    }

    private var bracketsQuoteNames: Bool { engine == .sqlserver || engine == .sqlite }
}

extension SchemaSnapshot.Engine {
    /// SQLite keeps a type as it was typed and reads it without regard to
    /// case. MySQL 8.0.19 stopped writing the display width of an integer,
    /// which says nothing about its values; `tinyint(1)` is still written and
    /// so are the ones with ZEROFILL
    /// (https://dev.mysql.com/doc/relnotes/mysql/8.0/en/news-8-0-19.html).
    func columnType(_ type: String) -> String {
        switch self {
        case .mysql, .mariadb:
            let words = type.lowercased()
            guard !words.hasPrefix("tinyint(1)"), !words.contains("zerofill") else { return type }
            return type.replacingOccurrences(
                of: #"^(tinyint|smallint|mediumint|int|bigint|year)\(\d+\)"#, with: "$1", options: [.regularExpression, .caseInsensitive]
            )
        case .sqlite:
            return SpelledText.joined(CatalogToken.all(in: type).map { token in
                let text = token.kind == .word ? token.text.lowercased() : token.text
                return SpelledText.Piece(kind: token.kind, text: text, space: "")
            })
        case .postgres, .sqlserver:
            return type
        }
    }

    /// Whether two types are one, also when the versions of two servers or the
    /// search paths of two accounts write it differently.
    func isSameType(_ one: String, _ other: String) -> Bool {
        one == other || SearchPath.isSame(columnType(one), columnType(other))
    }
}

extension TableRules {
    /// Who wrote the query of a view is no part of it. The kind of a table is
    /// missing in what an earlier version of the app read. Why a part is not
    /// known differs from one reading to the next.
    mutating func leaveOutWhatIsNoDifference() { (viewRelease, tableKind, isBeyondLooks) = (nil, nil, nil) }

    /// Whether they say nothing about the comment of the table or view, not
    /// even that the server did not give it.
    var isWithoutCommentFact: Bool { comment == nil && unknown?.contains("comment") != true }

    /// Leaves them as they are where nothing is said of the comment.
    mutating func leaveOutComment() {
        comment = nil
        guard let all = unknown, all.contains("comment") else { return }
        let others = all.filter { $0 != "comment" }
        unknown = others.isEmpty ? nil : others
    }
}
