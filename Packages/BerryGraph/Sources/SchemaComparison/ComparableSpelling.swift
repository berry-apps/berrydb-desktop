import BerryDriverKit
import BerryStore
import Foundation

/// Brings the definitions of one side to a spelling in which two databases
/// with the same schema read the same: without the name of a schema that is
/// called otherwise on the other side, without what the server or the version
/// adds, and under the names a confirmed rename gives.
///
/// Two texts are only made equal where the engine takes them for one. What is
/// left is reported, so a doubt ends in a difference and not in silence.
struct ComparableSpelling: Sendable, Equatable {
    let engine: SchemaSnapshot.Engine
    let ignored: Set<SchemaComparison.Ignorable>
    /// The schema whose name is left out, because its counterpart has
    /// another one.
    var ownSchema: String?
    /// The tables that go by another name here, with the name to use.
    var tables: [TableRename] = []
    /// The same for the columns of each table, by the name the table has
    /// here.
    var columns: [ColumnRename] = []

    struct TableRename: Sendable, Equatable {
        let schema: String?
        let here: String
        let name: String
    }

    struct ColumnRename: Sendable, Equatable {
        let schema: String?
        /// Its name on this side.
        let table: String
        let here: String
        let name: String
    }

    /// What the rules of both sides tell better than their definitions.
    struct Covered {
        /// The primary key, which is a constraint there.
        var keys = false
        var indexes = false
        /// The columns whose default one side was not given, by the names of
        /// `unreadDefaults(of:)`.
        var defaults: Set<String> = []
    }

    /// Without what `covered` names.
    func definition(_ object: SchemaSnapshot.Object, without covered: Covered) -> SchemaDefinition? {
        guard let definition = object.definition else { return nil }
        let names = columnNames(of: object.key)
        let columns = definition.columns.map { column -> SchemaDefinition.Column in
            let name = names[column.name] ?? column.name
            return SchemaDefinition.Column(
                name: name, type: columnType(column.type), nullable: column.nullable,
                defaultValue: covered.defaults.contains(name) ? nil : column.defaultValue.map(defaultValue),
                primaryKey: !covered.keys && column.primaryKey
            )
        }
        let indexes: [SchemaDefinition.Index] = covered.indexes ? [] : definition.indexes.map { index in
            SchemaDefinition.Index(name: index.name, unique: index.unique, columns: index.columns.map { names[$0] ?? $0 })
        }
        return SchemaDefinition(columns: columns, indexes: indexes)
    }

    func unreadDefaults(of object: SchemaSnapshot.Object) -> Set<String> {
        let names = columnNames(of: object.key)
        let columns = (object.rules?.columns ?? []).filter { $0.unknown?.contains("default") == true }
        return Set(columns.map { names[$0.name] ?? $0.name })
    }

    /// MySQL gives a text without its quotes, so its spaces belong to the
    /// value
    /// (https://dev.mysql.com/doc/refman/8.4/en/information-schema-columns-table.html).
    private func defaultValue(_ sql: String) -> String { engine == .mysql ? sql : text(sql, columns: [:]) }

    func rules(_ object: SchemaSnapshot.Object) -> TableRules? {
        guard var rules = object.rules else { return nil }
        let names = columnNames(of: object.key)
        func renamed(_ name: String) -> String { names[name] ?? name }
        rules.columns = columnRules(of: object, rules, names)
        rules.collation = nil
        for place in rules.constraints.indices {
            let constraint = rules.constraints[place]
            rules.constraints[place].name = constraint.name.map { self.constraint($0, of: object.key.name) }
            rules.constraints[place].columns = constraint.columns.map { $0.map(renamed) }
            rules.constraints[place].definition = constraint.definition.map { text($0, columns: names) }
        }
        for place in rules.indexes.indices {
            let index = rules.indexes[place]
            rules.indexes[place].name = constraint(index.name, of: object.key.name)
            rules.indexes[place].included = index.included.map { $0.map(renamed) }
            rules.indexes[place].filter = index.filter.map { text($0, columns: names) }
            rules.indexes[place].parts = index.parts.map { part in
                let isExpression = part.isExpression == true
                return TableRules.Index.Part(
                    isExpression ? text(part.text, columns: names) : renamed(part.text), isExpression: isExpression, options: part.options
                )
            }
        }
        for place in rules.foreignKeys.indices {
            let key = rules.foreignKeys[place]
            let target = SchemaObjectKey(database: key.referencedSchema, name: key.referencedTable ?? "", kind: "table")
            let targetNames = columnNames(of: target)
            rules.foreignKeys[place].name = key.name.map { constraint($0, of: object.key.name) }
            rules.foreignKeys[place].columns = key.columns.map(renamed)
            rules.foreignKeys[place].referencedColumns = key.referencedColumns.map { targetNames[$0] ?? $0 }
            rules.foreignKeys[place].referencedTable = key.referencedTable.map { table(schema: key.referencedSchema, $0) }
            if key.referencedSchema == ownSchema { rules.foreignKeys[place].referencedSchema = nil }
        }
        rules.viewText = rules.viewText.map(query)
        return rules
    }

    /// The name of a table under which it has its counterpart.
    func table(schema: String?, _ name: String) -> String {
        tables.first { $0.here == name && $0.schema == schema }?.name ?? name
    }

    private func columnNames(of table: SchemaObjectKey) -> [String: String] {
        let own = columns.filter { $0.table == table.name && $0.schema == table.database }
        return Dictionary(own.map { ($0.here, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: - Columns

    private func columnRules(
        of object: SchemaSnapshot.Object, _ rules: TableRules, _ names: [String: String]
    ) -> [TableRules.Column] {
        var known = rules.columns
        // Where a table has a collation of its own, its columns name theirs
        // only when it is another one. Two tables with different collations
        // would then have the same columns.
        if let collation = rules.collation, let definition = object.definition {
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
            facts.expression = column.expression.map { text($0, columns: names) }
            facts.generation = column.generation
            facts.identity = column.identity
            facts.onUpdate = column.onUpdate
            facts.isInvisible = column.isInvisible
            facts.unknown = column.unknown
            return facts
        }
    }

    private static let textTypes = ["char", "varchar", "tinytext", "text", "mediumtext", "longtext", "enum", "set"]

    /// Of MySQL and MariaDB, the engines whose tables have a collation.
    private static func holdsText(_ type: String) -> Bool {
        textTypes.contains(String(type.lowercased().prefix { $0.isLetter }))
    }

    /// MySQL 8.0.30 and MariaDB 10.6 began to write `utf8mb3` where they
    /// wrote `utf8`
    /// (https://dev.mysql.com/doc/refman/8.4/en/charset-unicode-utf8mb3.html).
    private static func collation(_ name: String) -> String {
        name.hasPrefix("utf8_") ? "utf8mb3_\(name.dropFirst(5))" : name
    }

    /// SQLite keeps a type as it was typed and reads it without regard to
    /// case. MySQL 8.0.19 stopped writing the display width of an integer,
    /// which says nothing about its values; `tinyint(1)` is still written and
    /// so are the ones with ZEROFILL
    /// (https://dev.mysql.com/doc/relnotes/mysql/8.0/en/news-8-0-19.html).
    private func columnType(_ type: String) -> String {
        switch engine {
        case .mysql, .mariadb:
            let words = type.lowercased()
            guard !words.hasPrefix("tinyint(1)"), !words.contains("zerofill") else { return type }
            return type.replacingOccurrences(
                of: #"^(tinyint|smallint|mediumint|int|bigint|year)\(\d+\)"#, with: "$1", options: [.regularExpression, .caseInsensitive]
            )
        case .sqlite:
            return joined(CatalogToken.all(in: type).map { token in
                (kind: token.kind, text: token.kind == .word ? token.text.lowercased() : token.text)
            })
        case .postgres, .sqlserver:
            return text(type, columns: [:])
        }
    }

    // MARK: - Names the server makes

    /// The name without the number a server puts into one it chooses itself,
    /// which is another in each database. SQL Server ends `PK__orders__` with
    /// a hash of the object's id, and MySQL and MariaDB count.
    private func constraint(_ name: String, of table: String) -> String {
        switch engine {
        case .sqlserver:
            return name.replacingOccurrences(of: #"^((PK|UQ|DF|CK|FK)__.+?)_*[0-9A-F]{8,16}$"#, with: "$1", options: .regularExpression)
        case .mysql, .mariadb:
            for ending in ["_ibfk_", "_chk_"] where name.hasPrefix(table + ending) {
                let number = name.dropFirst(table.count + ending.count)
                if !number.isEmpty, number.allSatisfy(\.isNumber) { return "\(table)\(ending.dropLast())" }
            }
            return name.range(of: #"^CONSTRAINT_\d+$"#, options: .regularExpression) == nil ? name : "CONSTRAINT"
        case .postgres, .sqlite:
            return name
        }
    }

    // MARK: - Texts

    private typealias Word = (kind: CatalogToken.Kind, text: String)

    /// A default, a condition or an expression, with one spacing and without
    /// the parentheses around all of it, which SQL Server adds: `((0))`.
    func text(_ sql: String, columns: [String: String]) -> String {
        let tokens = CatalogToken.all(in: sql)
        let new = replacements(of: tokens, columns: columns)
        var words: [Word] = []
        for (token, text) in zip(tokens, new) where token.kind != .comment {
            if let text { words.append((kind: token.kind, text: text)) }
        }
        while let inner = Self.unwrapped(words) { words = inner }
        return joined(words)
    }

    /// The query of a view with its own line breaks.
    private func query(_ sql: String) -> String {
        guard ownSchema != nil || !tables.isEmpty else { return sql }
        let tokens = CatalogToken.all(in: sql)
        var result = ""
        var end = sql.startIndex
        for (token, text) in zip(tokens, replacements(of: tokens, columns: [:])) {
            result.append(contentsOf: sql[end..<token.source.startIndex])
            result.append(text ?? "")
            end = token.source.endIndex
        }
        result.append(contentsOf: sql[end...])
        return result
    }

    /// What stands for each token, nil for one that is left out: the name of
    /// the own schema and the dot behind it.
    private func replacements(of tokens: [CatalogToken], columns: [String: String]) -> [String?] {
        var result: [String?] = tokens.map(\.text)
        let isName = { (token: CatalogToken) in token.kind == .word || token.kind == .quotedName }
        for (place, token) in tokens.enumerated() {
            guard result[place] != nil else { continue }
            switch token.kind {
            case .word, .quotedName:
                if token.source.first == "[", !bracketsQuoteNames {
                    // The subscript or the elements of an array.
                    let inside = String(token.source.dropFirst().dropLast())
                    result[place] = "[" + text(inside, columns: columns) + "]"
                    continue
                }
                let isQualifier = place + 2 < tokens.count && tokens[place + 1].text == "." && isName(tokens[place + 2])
                let follows = place > 0 && tokens[place - 1].text == "."
                if isQualifier, !follows, isOwnSchema(token.name) {
                    result[place] = nil
                    result[place + 1] = nil
                } else if let name = renamed(token.name, columns: columns) {
                    result[place] = Self.quoted(name, like: token)
                }
            case .string:
                // `nextval('app.orders_id_seq'::regclass)`
                let isObject = place + 3 < tokens.count && tokens[place + 1].text == ":" && tokens[place + 2].text == ":"
                    && tokens[place + 3].isWord("regclass")
                if isObject, let own = ownSchema {
                    for prefix in ["'\(own).", "'\"\(own)\"."] where token.text.hasPrefix(prefix) {
                        result[place] = "'\(token.text.dropFirst(prefix.count))"
                    }
                }
            case .comment, .symbol: break
            }
        }
        return result
    }

    /// The others can show what was typed, in whatever case.
    private func isOwnSchema(_ name: String) -> Bool {
        guard let ownSchema else { return false }
        guard engine != .postgres, engine != .sqlite else { return name == ownSchema }
        return name.compare(ownSchema, options: .caseInsensitive) == .orderedSame
    }

    private func renamed(_ name: String, columns: [String: String]) -> String? {
        columns[name] ?? tables.first { $0.here == name }?.name
    }

    private static func quoted(_ name: String, like token: CatalogToken) -> String {
        guard token.kind == .quotedName, let open = token.source.first, let close = token.source.last else { return name }
        return "\(open)\(name.replacingOccurrences(of: String(close), with: "\(close)\(close)"))\(close)"
    }

    private static func unwrapped(_ words: [Word]) -> [Word]? {
        guard words.count > 2, words.first?.text == "(", words.last?.text == ")" else { return nil }
        var depth = 0
        for (place, word) in words.enumerated() where word.kind == .symbol {
            if word.text == "(" { depth += 1 }
            if word.text == ")" { depth -= 1 }
            if depth == 0 { return place == words.count - 1 ? Array(words.dropFirst().dropLast()) : nil }
        }
        return nil
    }

    /// One spacing for all, which depends on the words and not on the spaces
    /// that were between them.
    private func joined(_ words: [Word]) -> String {
        var result = ""
        var last: Word?
        for word in words {
            if let last, needsSpace(last, word) { result += " " }
            result += word.text
            last = word
        }
        return result
    }

    private var bracketsQuoteNames: Bool { engine == .sqlserver || engine == .sqlite }

    private func needsSpace(_ first: Word, _ second: Word) -> Bool {
        if second.text.hasPrefix("["), !bracketsQuoteNames { return false }
        if [".", ":", "("].contains(first.text) || [".", ":", ",", ")", "("].contains(second.text) { return false }
        // The signs of an operator, as in `>=`.
        return !(first.kind == .symbol && second.kind == .symbol) || first.text == ")" || first.text == ","
    }
}
