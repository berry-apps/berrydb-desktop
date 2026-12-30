import Foundation

/// The rules of a SQLite file's tables, which libSQL keeps in the same
/// catalog. The pragmas tell neither a check nor the expression of a column
/// or an index, so those come from the statement in `sqlite_schema`
/// (https://www.sqlite.org/schematab.html).
package struct SQLiteRules: Sendable {
    private let query: SQLiteKeys.Query
    private let dialect: any SQLDialect

    package init(dialect: any SQLDialect, query: @escaping SQLiteKeys.Query) {
        self.dialect = dialect
        self.query = query
    }

    package func rules(of refs: [TableRef]) async throws -> [TableRef: TableRules] {
        let names = refs.map { dialect.stringLiteral($0.name) }.joined(separator: ", ")
        var tables: [String: TableRules] = [:]
        for row in try await query("SELECT type, name, sql FROM sqlite_schema WHERE type IN ('table', 'view') AND name IN (\(names))") {
            guard let name = row.text(1) else { continue }
            var rules = Self.rules(isView: row.text(0) == "view", sql: row.text(2))
            // SQLite has no comments but those in the statement
            // (https://www.sqlite.org/lang_comment.html).
            rules.comment = ""
            tables[name.spelledOut] = rules
        }
        // `coll` and `desc` are those of the index, `cid` is -2 for an
        // expression (https://www.sqlite.org/pragma.html#pragma_index_xinfo).
        // An index of a constraint has no statement.
        let rows = try await query(
            """
            SELECT m.tbl_name, l.name, l."unique", l.origin, m.sql, x.name, x.cid, x."desc", x.coll, l.partial
            FROM sqlite_schema m JOIN pragma_index_list(m.tbl_name) l ON l.name = m.name JOIN pragma_index_xinfo(l.name) x
            WHERE m.type = 'index' AND m.tbl_name IN (\(names)) AND x.key = 1
            ORDER BY m.tbl_name, l.name, x.seqno
            """
        )
        var indexes: [(table: String, index: TableRules.Index, text: IndexText?)] = []
        for row in rows {
            guard let table = row.text(0)?.spelledOut, let name = row.text(1) else { continue }
            if indexes.last?.table != table || indexes.last?.index.name != name {
                let text = row.text(4).flatMap(IndexText.init)
                var index = TableRules.Index(name: name, method: nil, isUnique: row.integer(2) == 1)
                // The pragma says whether the index leaves rows out
                // (https://www.sqlite.org/pragma.html#pragma_index_list), and
                // only the statement says which.
                if row.integer(9) == 1 {
                    index.filter = text?.filter
                    if index.filter == nil { index.unknown = ["filter"] }
                }
                indexes.append((table, index, text))
            }
            let place = indexes.count - 1
            let written = indexes[place].text?.parts.dropFirst(indexes[place].index.parts.count).first
            var options: [String] = []
            // Left out of the statement, the collation is that of the column,
            // and an index built again from its columns takes the same one.
            let words = row.text(5) == nil ? [] : CatalogToken.all(in: written ?? "")
            let namesCollation = words.contains { $0.isWord("COLLATE") }
            let own = row.text(5).flatMap { Self.collation(of: $0, in: tables[table]) }
            let expected = own ?? (namesCollation ? nil : "BINARY")
            if let collation = row.text(8), collation.uppercased() != expected?.uppercased() {
                options.append("COLLATE \(collation)")
            }
            if row.integer(7) == 1 { options.append("DESC") }
            indexes[place].index.parts.append(.init(
                row.text(5) ?? written ?? "", isExpression: row.text(5) == nil,
                options: options.isEmpty ? nil : options.joined(separator: " ")
            ))
        }
        for entry in indexes { tables[entry.table]?.indexes.append(entry.index) }
        var result: [TableRef: TableRules] = [:]
        for ref in refs { result[ref] = tables[ref.name.spelledOut] }
        return result
    }

    package func checkConditions(of table: TableRef) async throws -> [TableCheck] {
        let sql = try await query("SELECT sql FROM sqlite_schema WHERE type = 'table' AND name = \(dialect.stringLiteral(table.name))")
        guard let row = sql.first else { return [] }
        return Self.rules(isView: false, sql: row.text(0)).constraints.filter { $0.kind == .check }.compactMap { check in
            check.definition.flatMap { TableCheck(name: check.name, clause: $0) }
        }
    }

    /// What uses `columns` of `table`, by the names in the statements of the
    /// catalog. A view or a trigger can only be found that way. SQLite checks
    /// each of them itself and refuses a column that one uses, with two
    /// exceptions (observed with SQLite 3.54.0). A name in double quotes is a
    /// text without the column
    /// (https://www.sqlite.org/quirks.html#double_quoted_string_literals_are_accepted),
    /// and the view goes on with that. A column that a trigger only writes is
    /// not checked, see `TriggerWrites`.
    package func dependents(on table: TableRef, columns: [String], rules: TableRules?) async throws -> [ColumnDependent]? {
        guard let rules, rules.hasEveryCheck else { return nil }
        // A trigger spells its table as its statement does, see `SQLiteTriggers`.
        let rows = try await query(
            """
            SELECT s.type, s.name, s.sql, coalesce(o.name, s.tbl_name)
            FROM sqlite_schema s LEFT JOIN sqlite_schema o ON o.type IN ('table', 'view') AND o.name = s.tbl_name COLLATE NOCASE
            WHERE s.type IN ('view', 'trigger') ORDER BY s.type DESC, s.name
            """
        )
        let objects = rows.compactMap { row -> StoredObject? in
            guard let kind = row.text(0), let name = row.text(1) else { return nil }
            return StoredObject(kind: kind, name: name, sql: row.text(2) ?? "", table: row.text(3) ?? name)
        }
        return rules.dependents(of: columns) + Self.readers(of: table.name, columns: columns, among: objects)
    }

    /// A view or a trigger.
    struct StoredObject {
        let kind: String
        let name: String
        /// The table a trigger stands on. For a view its own name.
        let table: String
        let tokens: [CatalogToken]
        let names: Set<String>

        init(kind: String, name: String, sql: String, table: String) {
            self.kind = kind
            self.name = name
            self.table = table
            tokens = CatalogToken.all(in: sql).filter { $0.kind != .comment }
            names = Set(tokens.filter { $0.kind != .symbol }.map { $0.name.lowercased() })
        }
    }

    static func readers(of table: String, columns: [String], among objects: [StoredObject]) -> [ColumnDependent] {
        // A view can read the table through another view.
        var sources: Set<String> = [table.lowercased()]
        var isGrowing = true
        while isGrowing {
            let views = objects.filter { $0.kind == "view" && !$0.names.isDisjoint(with: sources) }.map { $0.name.lowercased() }
            let known = sources.count
            sources.formUnion(views)
            isGrowing = sources.count > known
        }
        var found: [ColumnDependent] = []
        for object in objects where !object.names.isDisjoint(with: sources) {
            let isTrigger = object.kind == "trigger"
            let writes = isTrigger ? TriggerWrites(object.tokens, on: object.table) : TriggerWrites()
            // Rows without a list of columns no longer fit the table.
            let writesAll = writes.wholeRows.contains(table.lowercased())
            let isElsewhere = isTrigger && object.table.lowercased() != table.lowercased()
            let title = "\(object.kind) \(object.name)" + (isElsewhere ? " on \(object.table)" : "")
            let routine = isTrigger ? RoutineID(kind: .trigger, name: object.name, table: TableRef(name: object.table)) : nil
            for column in columns {
                let named = outcome(of: column, in: object.tokens, writes: writes, to: sources)
                guard let result = writesAll ? ColumnDependent.Outcome.broken : named else { continue }
                var dependent = ColumnDependent(column: column, kind: .other, name: title, outcome: result, isCertain: false)
                dependent.routine = routine
                found.append(dependent)
            }
        }
        return found
    }

    /// Nil when no token is the name of the column. A column that is written
    /// counts before one that is read: `SET b = NEW.b` reads the column of
    /// another table, and then the server lets the written one go.
    private static func outcome(
        of column: String, in tokens: [CatalogToken], writes: TriggerWrites, to sources: Set<String>
    ) -> ColumnDependent.Outcome? {
        var outcome: ColumnDependent.Outcome?
        for (place, token) in tokens.enumerated() {
            let target = writes.columns[place]
            guard token.kind == .word || token.kind == .quotedName || target != nil else { continue }
            guard token.name.lowercased() == column.lowercased() else { continue }
            if let target {
                if sources.contains(target) { return .broken }
                continue
            }
            let isQualified = place > 0 && tokens[place - 1].source == "."
            if token.source.first == "\"", !isQualified { return .broken }
            outcome = .refused
        }
        return outcome
    }

    /// What a trigger writes, and the columns of its `UPDATE OF`. SQLite does
    /// not look at these names when a column is removed. Afterwards the
    /// statement that fires the trigger fails with "no such column", and a
    /// trigger on `UPDATE OF` that column alone never fires again (observed
    /// with SQLite 3.54.0). RENAME COLUMN changes the names in the trigger.
    package struct TriggerWrites {
        /// The table of each written column, in lower case, by the place of
        /// the token that names the column.
        private(set) var columns: [Int: String] = [:]
        /// The tables that get rows without a list of columns.
        private(set) var wholeRows: Set<String> = []
        /// The table of each INSERT, REPLACE, UPDATE and DELETE, as it is
        /// written and in the order of the statement.
        package private(set) var tables: [String] = []

        package init() {}

        /// `tokens` are those of the statement, without comments.
        package init(_ tokens: [CatalogToken], on table: String) {
            func isWord(_ place: Int, _ word: String) -> Bool { tokens.indices.contains(place) && tokens[place].isWord(word) }
            func name(at place: Int) -> String { tokens.indices.contains(place) ? tokens[place].name : "" }
            var inserted = ""
            var updated = ""
            let of = tokens.firstIndex { $0.isWord("OF") } ?? tokens.count
            let on = tokens[of...].firstIndex { $0.isWord("ON") } ?? tokens.count
            // Both only grow, so that a text of many BEGIN or SET is not read
            // again from each of them.
            var firstUnread = of
            var endOfColumns = 0
            for place in tokens.indices {
                if isWord(place, "BEGIN"), isWord(of - 1, "UPDATE") {
                    while firstUnread < min(on, place) {
                        columns[firstUnread] = table.lowercased()
                        firstUnread += 1
                    }
                } else if isWord(place, "DELETE"), isWord(place + 1, "FROM") {
                    tables.append(name(at: place + 2))
                } else if place < endOfColumns {
                    continue
                } else if isWord(place, "INTO") {
                    inserted = name(at: place + 1)
                    tables.append(inserted)
                    let next = isWord(place + 2, "AS") ? place + 4 : place + 2
                    if tokens.indices.contains(next), tokens[next].text == "(" {
                        endOfColumns = addList(from: next, in: tokens, of: inserted.lowercased())
                    } else {
                        wholeRows.insert(inserted.lowercased())
                    }
                } else if isWord(place, "UPDATE") {
                    // `ON CONFLICT … DO UPDATE SET` has the table of the INSERT.
                    let next = isWord(place + 1, "OR") ? place + 3 : place + 1
                    updated = isWord(place - 1, "DO") ? inserted : name(at: next)
                } else if isWord(place, "SET") {
                    if !updated.isEmpty { tables.append(updated) }
                    endOfColumns = addAssignments(from: place + 1, in: tokens, of: updated.lowercased())
                }
            }
        }

        /// The names in parentheses. Gives the place behind them.
        private mutating func addList(from open: Int, in tokens: [CatalogToken], of table: String) -> Int {
            var place = open + 1
            while place < tokens.count, tokens[place].text != ")" {
                columns[place] = table
                place += 1
            }
            return place + 1
        }

        /// `a = 1, (b, c) = (2, 3)` up to the clause behind it, whose place it
        /// gives.
        private mutating func addAssignments(from start: Int, in tokens: [CatalogToken], of table: String) -> Int {
            var place = start
            while place < tokens.count {
                if tokens[place].text == "(" {
                    place = addList(from: place, in: tokens, of: table)
                } else {
                    columns[place] = table
                    place += 1
                }
                var depth = 0
                while place < tokens.count, depth > 0 || tokens[place].text != "," {
                    let token = tokens[place]
                    if token.text == "(" { depth += 1 }
                    if token.text == ")" { depth -= 1 }
                    // `a IS DISTINCT FROM b` is a part of the value.
                    let isFrom = token.isWord("FROM") && !tokens[place - 1].isWord("DISTINCT")
                    if depth == 0, token.text == ";" || token.isWord("WHERE") || isFrom { return place }
                    place += 1
                }
                place += 1
            }
            return place
        }
    }

    /// The collation of a column, BINARY when it names none
    /// (https://www.sqlite.org/datatype3.html#collation). Nil when the
    /// statement of the table was not understood.
    private static func collation(of column: String, in rules: TableRules?) -> String? {
        guard let rules, rules.unknown?.contains("columns") != true else { return nil }
        return rules.columns.first { $0.name == column }?.collation ?? "BINARY"
    }

    static func rules(isView: Bool, sql: String?) -> TableRules {
        if isView { return TableRules(viewText: sql, unknown: sql == nil ? ["view_text"] : nil) }
        // The module of a virtual table decides what it has, by its name and
        // arguments.
        if let sql, sql.range(of: #"^\s*CREATE\s+VIRTUAL\s"#, options: [.regularExpression, .caseInsensitive]) != nil {
            let tokens = CatalogToken.all(in: sql)
            guard let using = tokens.firstIndex(where: { $0.isWord("USING") }) else { return TableRules(unknown: ["options"]) }
            var rules = TableRules()
            rules.options = [tokens[using...].sourceText]
            return rules
        }
        guard let sql, let text = CreateTableText(sql, quotesNames: false) else {
            return TableRules(unknown: ["columns", "constraints", "options"])
        }
        var rules = TableRules()
        rules.options = Self.options(ofTable: sql)
        for item in text.items {
            switch item {
            case .column(let column):
                let (facts, constraints) = Self.rules(of: column)
                if !facts.isPlain { rules.columns.append(facts) }
                rules.constraints += constraints
            case .other(let name, let keyword, let text):
                let kind: TableRules.Constraint.Kind? = switch keyword {
                case "PRIMARY": .primaryKey
                case "UNIQUE": .unique
                case "CHECK": .check
                default: nil
                }
                guard let kind else { continue }
                // `PRIMARY KEY (a, b DESC)`: each part begins with its column.
                let columns = kind == .check ? nil : IndexText(list: CatalogToken.all(in: text))?.columns
                rules.constraints.append(.init(name: name, kind: kind, columns: columns, definition: text))
            }
        }
        return rules
    }

    /// The words behind the list of columns
    /// (https://www.sqlite.org/syntax/table-options.html).
    private static func options(ofTable sql: String) -> [String]? {
        let tokens = CatalogToken.all(in: sql).filter { $0.kind != .comment }
        guard let open = tokens.firstIndex(where: { $0.text == "(" }) else { return nil }
        var depth = 0
        let end = tokens[open...].firstIndex { token in
            if token.text == "(" { depth += 1 }
            if token.text == ")" { depth -= 1 }
            return depth == 0
        }
        guard let end else { return nil }
        let words = tokens[(end + 1)...]
        var options: [String] = []
        if words.contains(where: { $0.isWord("STRICT") }) { options.append("STRICT") }
        if words.contains(where: { $0.isWord("ROWID") }) { options.append("WITHOUT ROWID") }
        return options.isEmpty ? nil : options
    }

    private static func rules(of column: ColumnClauses) -> (TableRules.Column, [TableRules.Constraint]) {
        var facts = TableRules.Column(name: column.name)
        facts.collation = column.value(of: .collation)
        if let generation = column.generation {
            facts.expression = generation.expression
            facts.generation = generation.isStored ? .stored : .virtual
            let words = [column.type, column.isNullable ? "" : "NOT NULL"].filter { !$0.isEmpty }
            facts.declared = words.joined(separator: " ")
        }
        var constraints: [TableRules.Constraint] = []
        var name: String?
        for clause in column.clauses {
            let value = CatalogToken.all(in: clause.value)
            switch clause.kind {
            case .other("CONSTRAINT"):
                name = value.first?.name
                continue
            case .other("PRIMARY"):
                if value.contains(where: { $0.isWord("AUTOINCREMENT") }) { facts.identity = "AUTOINCREMENT" }
                constraints.append(.init(name: name, kind: .primaryKey, columns: [column.name], definition: clause.text))
            case .other("UNIQUE"):
                constraints.append(.init(name: name, kind: .unique, columns: [column.name], definition: clause.text))
            case .other("CHECK"):
                constraints.append(.init(name: name, kind: .check, columns: [column.name], definition: clause.text))
            default: break
            }
            name = nil
        }
        return (facts, constraints)
    }

    /// The parts and the condition of a CREATE INDEX statement.
    struct IndexText {
        let parts: [String]
        /// The first name of each part.
        let columns: [String]
        let filter: String?

        init?(_ sql: String) {
            let tokens = CatalogToken.all(in: sql)
            guard let on = tokens.firstIndex(where: { $0.isWord("ON") }) else { return nil }
            self.init(list: Array(tokens[on...]))
        }

        init?(list tokens: [CatalogToken]) {
            guard let open = tokens.firstIndex(where: { $0.text == "(" }) else { return nil }
            var parts: [String] = []
            var depth = 0
            var start = open + 1
            var end: Int?
            for index in open..<tokens.count where end == nil {
                switch tokens[index].text {
                case "(": depth += 1
                case ")":
                    depth -= 1
                    if depth == 0 {
                        parts.append(Self.expression(tokens[start..<index]))
                        end = index
                    }
                case "," where depth == 1:
                    parts.append(Self.expression(tokens[start..<index]))
                    start = index + 1
                default: break
                }
            }
            guard let end else { return nil }
            self.parts = parts
            columns = parts.map { CatalogToken.all(in: $0).first?.name ?? "" }
            let rest = tokens[(end + 1)...].drop { $0.kind == .comment }
            filter = rest.first?.isWord("WHERE") == true ? rest.dropFirst().sourceText : nil
        }

        /// Without the order, which the catalog has.
        private static func expression(_ tokens: ArraySlice<CatalogToken>) -> String {
            let ordered = tokens.last.map { $0.isWord("DESC") || $0.isWord("ASC") } ?? false
            return (ordered ? tokens.dropLast() : tokens).sourceText
        }
    }
}
