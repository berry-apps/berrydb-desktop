import BerryDriverKit

/// What the names in a plan stand for. SQLite names a table by its alias in
/// the statement and nothing else: `FROM customers c` gives `SCAN c`.
///
/// A name that could stand for two things is `unmatched`, because a table
/// taken for another one, or for a subquery, would make the plan say
/// something untrue.
struct PlanNames: Sendable {
    enum Meaning: Sendable, Equatable {
        case table(String)
        /// A result with one of `builtAs` as its name in the plan, read
        /// `uses` times.
        case derived(builtAs: Set<String>, uses: Int)
        case unmatched
    }

    /// Whether the statement reads a view whose definition is not known, or
    /// something that is not in the list and could be one. A plan uses the
    /// aliases written inside the view, so then any name in it can stand for
    /// any table.
    private(set) var hidesNames = false
    /// Whether the statement or a view it reads has a LIMIT, which a plan
    /// does not show.
    private(set) var limitsRows = false
    /// Whether the statement writes, which can fire triggers. A plan leaves
    /// their steps out.
    private(set) var writes = false

    private enum Use: Sendable, Equatable {
        case table(String)
        case derived(builtAs: String)
        case unlisted
    }

    private var uses: [String: [Use]] = [:]
    /// The queries that read each name.
    private var queries: [String: [SourceParser.Query]] = [:]
    private let tables: [String: String]
    private let views: Set<String>

    /// `definitions` are the CREATE VIEW statements of the views that are
    /// read, by name in lower case.
    init(statement: String, objects: [SchemaObject], definitions: [String: String] = [:], driver: DriverID) {
        tables = Dictionary(
            objects.filter { $0.kind == .table }.map { ($0.name.lowercased(), $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        views = Set(objects.filter { $0.kind == .view }.map { $0.name.lowercased() })
        add(statement, isDefinition: false, driver: driver)
        // A view can read others.
        var known: Set<String> = [], waiting = Array(viewsRead)
        while let view = waiting.popLast() {
            guard known.insert(view).inserted else { continue }
            guard let definition = definitions[view] else {
                hidesNames = true
                continue
            }
            viewsRead = []
            add(definition, isDefinition: true, driver: driver)
            waiting += viewsRead
        }
        viewsRead = known
    }

    /// The views that the statement and the known definitions read, by name
    /// in lower case.
    private(set) var viewsRead: Set<String> = []

    private mutating func add(_ sql: String, isDefinition: Bool, driver: DriverID) {
        for tokens in SQLLexer.lex(sql, driver: driver).statements {
            var parser = SourceParser(tokens: tokens.tokens, source: sql)
            parser.parse()
            limitsRows = limitsRows || parser.limitsRows
            if !isDefinition { writes = writes || parser.writes }
            for query in parser.queries {
                for name in Set(query.sources) { queries[name, default: []].append(query) }
            }
            for source in parser.sources { add(source) }
        }
    }

    // MARK: Conditions

    /// Whether `planName` is the only source of its query, and the query
    /// compares a column in a way an index can answer.
    func isOnlySourceWithCondition(_ planName: String) -> Bool {
        guard let queries = queries[planName.lowercased()] else { return false }
        return queries.allSatisfy { $0.sources.count == 1 && $0.canUseIndex }
    }

    /// Whether every query that reads `planName` compares a column of it in a
    /// way an index can answer.
    func comparesColumns(of planName: String) -> Bool {
        let name = planName.lowercased()
        guard let queries = queries[name] else { return false }
        return queries.allSatisfy { query in
            query.canUseIndex && (query.sources.count == 1 || query.qualifiers.contains(name))
        }
    }

    // MARK: Names

    /// Whether the statement or the database has `planName`.
    func isKnown(_ planName: String) -> Bool {
        let name = planName.lowercased()
        return uses[name] != nil || tables[Self.withoutMain(name)] != nil
    }

    private static func withoutMain(_ name: String) -> String {
        name.hasPrefix("main.") ? String(name.dropFirst(5)) : name
    }

    private mutating func add(_ source: SourceParser.Source) {
        let name = source.name.lowercased()
        let use: Use
        switch source.kind {
        case .subquery, .commonTable:
            use = .derived(builtAs: name)
        case .function:
            use = .unlisted
        case .object(let schema):
            let isMain = schema == nil || schema?.lowercased() == "main"
            if isMain, let table = tables[name] {
                use = .table(table)
            } else if isMain, views.contains(name) {
                viewsRead.insert(name)
                use = .derived(builtAs: name)
            } else if isMain, name.hasPrefix("sqlite_") {
                // SQLite reserves these names for tables of its own, which no
                // list of tables shows.
                use = .table(source.name)
            } else {
                hidesNames = true
                use = .unlisted
            }
            if let schema, source.alias == nil {
                uses["\(schema.lowercased()).\(name)", default: []].append(use)
            }
        }
        uses[source.alias?.lowercased() ?? name, default: []].append(use)
    }

    func meaning(of planName: String) -> Meaning {
        let name = planName.lowercased()
        let bare = Self.withoutMain(name)
        guard let uses = uses[name] else {
            // The check of a foreign key names a table the statement does not.
            return hidesNames ? .unmatched : tables[bare].map(Meaning.table) ?? .unmatched
        }
        var found: Set<String> = [], builtAs: Set<String> = []
        for use in uses {
            switch use {
            case .table(let table): found.insert(table)
            case .derived(let name): builtAs.insert(name)
            case .unlisted: return .unmatched
            }
        }
        // The check of a foreign key can read a table that has the name of an
        // alias or a subquery in the statement.
        let isAlsoTable = writes && tables[bare] != nil
        if found.isEmpty { return isAlsoTable ? .unmatched : .derived(builtAs: builtAs, uses: uses.count) }
        guard builtAs.isEmpty, found.count == 1, let table = found.first else { return .unmatched }
        if hidesNames { return .unmatched }
        return isAlsoTable && table.lowercased() != bare ? .unmatched : .table(table)
    }
}

/// Finds what a statement reads and writes, with the alias of each.
private struct SourceParser {
    struct Source {
        enum Kind {
            case object(schema: String?)
            case function
            case commonTable
            case subquery
        }

        var kind: Kind
        var name: String
        var alias: String?
    }

    /// One SELECT, or the statement that writes.
    struct Query {
        /// The names a plan uses for what it reads, in lower case.
        var sources: [String] = []
        /// The names in front of a dot in WHERE and ON, in lower case.
        var qualifiers: Set<String> = []
        fileprivate var isInCondition = false
        /// The WHERE of an upsert is about the rows that are written.
        fileprivate var isUpsert = false
        fileprivate var comparesColumn = false
        fileprivate var hasOperator = false
        fileprivate var hasPattern = false

        /// Whether WHERE or ON compares a column by an operator that an index
        /// can answer. A pattern can begin with a wildcard, and then none
        /// can.
        var canUseIndex: Bool { comparesColumn && hasOperator && !hasPattern }
    }

    /// What is open between two parentheses.
    private struct Frame {
        /// The position in `queries`.
        var query = 0
        /// Whether these are the arguments of a function.
        var isCall = false
        var isInFrom = false
        var expectsSource = false
        var commonTables: Set<String> = []
        /// Whether an alias after the closing parenthesis names a result.
        var isSource = false
    }

    private(set) var sources: [Source] = []
    private(set) var queries = [Query()]
    private(set) var limitsRows = false
    private(set) var writes = false

    private let tokens: [SQLToken]
    private let source: String
    private var position = 0
    private var frames = [Frame()]

    init(tokens: [SQLToken], source: String) {
        self.tokens = tokens
        self.source = source
    }

    mutating func parse() {
        while position < tokens.count {
            let token = tokens[position]
            if queries[query].isInCondition { noteCondition() }
            switch token.kind {
            case .punctuation("("): open()
            case .punctuation(")"): close()
            case .punctuation(","):
                if frames[frames.count - 1].isInFrom { frames[frames.count - 1].expectsSource = true }
                position += 1
            case .word: read(word: word(at: position) ?? "", depth: token.depth)
            default: readSource(orSkip: true)
            }
        }
    }

    private var query: Int { frames[frames.count - 1].query }

    /// Notes what the token at `position` tells about a condition.
    private mutating func noteCondition() {
        let isNegated = word(at: position - 1) == "NOT"
        switch tokens[position].kind {
        case .punctuation("="):
            if !isPunctuation("!", at: position - 1) { queries[query].hasOperator = true }
        case .punctuation("<"):
            if !isPunctuation(">", at: position + 1) { queries[query].hasOperator = true }
        case .punctuation(">"):
            // `<>`, and `->` that reads JSON.
            if !isPunctuation("<", at: position - 1), !isPunctuation("-", at: position - 1) {
                queries[query].hasOperator = true
            }
        case .word:
            let word = word(at: position) ?? ""
            if ["LIKE", "GLOB", "REGEXP", "MATCH"].contains(word) {
                queries[query].hasPattern = true
            } else if word == "IN" || word == "BETWEEN" {
                if !isNegated { queries[query].hasOperator = true }
            } else if word == "IS" {
                if self.word(at: position + 1) == "NULL" { queries[query].hasOperator = true }
            } else if !Self.wordsOfConditions.contains(word) {
                noteColumn()
            }
        case .quotedIdentifier: noteColumn()
        default: break
        }
    }

    private mutating func noteColumn() {
        // An index on a column does not answer a comparison of what a
        // function makes of it.
        guard !frames[frames.count - 1].isCall else { return }
        if isPunctuation(".", at: position + 1), let name = name(at: position) {
            queries[query].qualifiers.insert(name.lowercased())
        } else if !isPunctuation("(", at: position + 1) {
            queries[query].comparesColumn = true
        }
    }

    private mutating func startQuery() {
        queries.append(Query())
        frames[frames.count - 1].query = queries.count - 1
    }

    private mutating func add(_ kind: Source.Kind, name: String, alias: String?) {
        sources.append(Source(kind: kind, name: name, alias: alias))
        queries[query].sources.append((alias ?? name).lowercased())
    }

    private mutating func open() {
        var frame = Frame(query: query)
        let isQuery = ["SELECT", "WITH", "VALUES"].contains(word(at: position + 1) ?? "")
        if let word = word(at: position - 1), !Self.wordsOfConditions.contains(word) {
            frame.isCall = !isQuery
        }
        frame.isCall = frame.isCall || frames[frames.count - 1].isCall && !isQuery
        if frames[frames.count - 1].expectsSource {
            frames[frames.count - 1].expectsSource = false
            frame.isSource = true
            // Without a query inside, the parentheses group a join.
            if !isQuery {
                frame.isInFrom = true
                frame.expectsSource = true
            }
        }
        frames.append(frame)
        if isQuery { startQuery() }
        position += 1
    }

    private mutating func close() {
        let closed = frames.count > 1 ? frames.removeLast() : Frame()
        position += 1
        if closed.isSource, let alias = readAlias() {
            add(.subquery, name: alias, alias: nil)
        }
    }

    private mutating func read(word: String, depth: Int) {
        let top = frames.count - 1
        switch word {
        case "FROM":
            // `a IS DISTINCT FROM b` compares.
            if self.word(at: position - 1) != "DISTINCT" {
                frames[top].isInFrom = true
                frames[top].expectsSource = true
            }
        case "JOIN":
            queries[query].isInCondition = false
            frames[top].expectsSource = true
        case "ON":
            if self.word(at: position + 1) == "CONFLICT" {
                queries[query].isUpsert = true
                queries[query].isInCondition = false
            } else {
                queries[query].isInCondition = true
            }
        case "UNION", "INTERSECT", "EXCEPT":
            startQuery()
            frames[top].isInFrom = false
        case "INTO":
            position += 1
            readSource(orSkip: false, takesColumnList: true)
            return
        case "IN" where !isPunctuation("(", at: position + 1):
            // `x IN orders` reads the first column of a table.
            position += 1
            readSource(orSkip: false)
            return
        case "UPDATE":
            writes = true
            position += 1
            if self.word(at: position) == "OR" { position += 2 }
            // `ON CONFLICT DO UPDATE SET` names no table.
            if self.word(at: position) != "SET" { readSource(orSkip: false, takesColumnList: true) }
            return
        case "INSERT", "DELETE":
            writes = true
        case "REPLACE":
            if !isPunctuation("(", at: position + 1) { writes = true }
        case "WITH":
            readCommonTables(depth: depth)
        case "LIMIT":
            limitsRows = true
            frames[top].isInFrom = false
            queries[query].isInCondition = false
        case "WHERE":
            frames[top].isInFrom = false
            queries[query].isInCondition = !queries[query].isUpsert
        case "SELECT", "GROUP", "ORDER", "HAVING", "WINDOW", "SET", "RETURNING", "VALUES":
            frames[top].isInFrom = false
            queries[query].isInCondition = false
        default:
            readSource(orSkip: true)
            return
        }
        position += 1
    }

    /// Reads the source at `position` where one is expected.
    private mutating func readSource(orSkip skips: Bool, takesColumnList: Bool = false) {
        let top = frames.count - 1
        guard !skips || frames[top].expectsSource, let first = name(at: position) else {
            position += 1
            return
        }
        frames[top].expectsSource = false
        position += 1
        var parts = [first]
        while isPunctuation(".", at: position), let next = name(at: position + 1) {
            parts.append(next)
            position += 2
        }
        let name = parts[parts.count - 1]
        if !takesColumnList, isPunctuation("(", at: position) {
            let depth = tokens[position].depth
            while position < tokens.count, !(isPunctuation(")", at: position) && tokens[position].depth == depth) {
                position += 1
            }
            position += 1
            add(.function, name: name, alias: readAlias())
            return
        }
        let isCommonTable = parts.count == 1 && frames.contains { $0.commonTables.contains(name.lowercased()) }
        let kind = isCommonTable ? Source.Kind.commonTable : .object(schema: parts.count > 1 ? parts[0] : nil)
        add(kind, name: name, alias: readAlias())
    }

    private mutating func readAlias() -> String? {
        if word(at: position) == "AS" {
            position += 1
        } else if let word = word(at: position), Self.wordsAfterSource.contains(word) {
            return nil
        }
        guard let alias = name(at: position) else { return nil }
        position += 1
        return alias
    }

    /// Notes the names a WITH at `position` declares. All at once, since a
    /// common table expression can read one that is declared after it.
    private mutating func readCommonTables(depth: Int) {
        var index = position + 1
        if word(at: index) == "RECURSIVE" { index += 1 }
        while let name = name(at: index) {
            frames[frames.count - 1].commonTables.insert(name.lowercased())
            index = end(ofGroupAfter: index, depth: depth, opensAfter: "AS")
            guard isPunctuation(",", at: index) else { return }
            index += 1
        }
    }

    /// The position after the parentheses that follow `keyword`.
    private func end(ofGroupAfter start: Int, depth: Int, opensAfter keyword: String) -> Int {
        var index = start
        while index < tokens.count, !(tokens[index].depth == depth && word(at: index) == keyword) { index += 1 }
        while index < tokens.count, !(tokens[index].depth == depth && isPunctuation(")", at: index)) { index += 1 }
        return index + 1
    }

    private func isPunctuation(_ scalar: Unicode.Scalar, at index: Int) -> Bool {
        tokens.indices.contains(index) && tokens[index].kind == .punctuation(scalar)
    }

    /// The keyword at `index` in capitals.
    private func word(at index: Int) -> String? {
        guard tokens.indices.contains(index), tokens[index].kind == .word else { return nil }
        return tokens[index].text(in: source).uppercased()
    }

    /// SQLite takes a string for a name as well: `FROM customers AS 'c'`
    /// (https://www.sqlite.org/lang_keywords.html).
    private func name(at index: Int) -> String? {
        guard tokens.indices.contains(index) else { return nil }
        switch tokens[index].kind {
        case .word: return tokens[index].text(in: source)
        case .quotedIdentifier, .string: return SQLStatementClassifier.unquoted(tokens[index].text(in: source))
        default: return nil
        }
    }

    /// Words in a condition that are neither a column nor a function.
    private static let wordsOfConditions: Set<String> = [
        "AND", "OR", "NOT", "IN", "IS", "NULL", "EXISTS", "BETWEEN", "LIKE", "GLOB", "REGEXP", "MATCH", "ESCAPE",
        "ISNULL", "NOTNULL", "DISTINCT", "FROM", "CASE", "WHEN", "THEN", "ELSE", "END", "COLLATE", "AS", "TRUE",
        "FALSE", "CURRENT_DATE", "CURRENT_TIME", "CURRENT_TIMESTAMP", "SELECT", "WHERE", "ON", "ALL", "ANY",
        "GROUP", "ORDER", "HAVING", "LIMIT", "WINDOW", "RETURNING", "UNION", "INTERSECT", "EXCEPT", "JOIN", "LEFT",
        "RIGHT", "FULL", "INNER", "CROSS", "NATURAL", "OUTER", "VALUES", "WITH", "SET",
    ]

    /// Words that end a source where an alias without AS could stand.
    private static let wordsAfterSource: Set<String> = [
        "WHERE", "GROUP", "ORDER", "HAVING", "LIMIT", "WINDOW", "UNION", "INTERSECT", "EXCEPT", "ON", "USING",
        "JOIN", "LEFT", "RIGHT", "FULL", "INNER", "CROSS", "NATURAL", "SET", "VALUES", "SELECT", "WITH", "FROM",
        "DEFAULT", "INDEXED", "NOT", "RETURNING",
    ]
}
