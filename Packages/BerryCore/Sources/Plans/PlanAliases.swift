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
    /// Whether the statement writes, which can fire triggers. A plan leaves
    /// their steps out.
    private(set) var writes = false

    private enum Use: Sendable, Equatable {
        case table(String)
        case derived(builtAs: String)
        case unlisted
    }

    private var uses: [String: [Use]] = [:]
    private let tables: [String: String]
    private let views: Set<String>
    private let temporaryNames: Set<String>?
    /// The schema that a name without one means, in lower case.
    private let mainSchema: String?
    /// The names without a schema that stand for a temporary table or view,
    /// while the database has one of the same name.
    private(set) var temporaryNamesakes: Set<String> = []

    init(statement: String, objects: [SchemaObject], schema: PlanSchema = PlanSchema(), driver: DriverID) {
        // MySQL can have `Orders` beside `orders`, and which one a plan means
        // is not looked into.
        tables = Dictionary(grouping: Set(objects.filter { $0.kind == .table }.map(\.name))) { $0.lowercased() }
            .compactMapValues { $0.count == 1 ? $0[0] : nil }
        views = Set(objects.filter { $0.kind == .view }.map { $0.name.lowercased() })
        temporaryNames = schema.temporaryNames
        mainSchema = driver == .mysql ? objects.first?.database?.lowercased() : "main"
        add(statement, isDefinition: false, driver: driver)
        // A view can read others.
        var known: Set<String> = [], waiting = Array(viewsRead)
        while let view = waiting.popLast() {
            guard known.insert(view).inserted else { continue }
            guard let definition = schema.viewDefinitions[view] else {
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
            if !isDefinition { writes = writes || parser.writes }
            for source in parser.sources { add(source) }
        }
    }

    /// The tables that are read or written under any name.
    var tablesNamed: Set<String> {
        Set(uses.values.joined().compactMap { use in
            if case .table(let table) = use { table } else { nil }
        })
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
            let isMain = schema.map { $0.lowercased() == mainSchema } ?? (temporaryNames?.contains(name) == false)
            if schema == nil, temporaryNames?.contains(name) == true, tables[name] != nil || views.contains(name) {
                temporaryNamesakes.insert(source.name)
            }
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
            // `CREATE TABLE … AS` writes into this one.
            if bare.hasPrefix("sqlite_"), name.hasPrefix("main.") { return .table(String(planName.dropFirst(5))) }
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
struct SourceParser {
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
        /// All parts of the name as it is written, the last one being `name`.
        var path: [String] = []
    }

    /// What is open between two parentheses.
    private struct Frame {
        var isInFrom = false
        var expectsSource = false
        var commonTables: Set<String> = []
        /// Whether an alias after the closing parenthesis names a result.
        var isSource = false
        /// Whether a FROM belongs to a function, as in
        /// `extract(year FROM ordered_at)`.
        var isExpression = false
    }

    private(set) var sources: [Source] = []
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

    private mutating func add(_ kind: Source.Kind, name: String, alias: String?, path: [String] = []) {
        sources.append(Source(kind: kind, name: name, alias: alias, path: path))
    }

    private mutating func open() {
        var frame = Frame()
        let first = word(at: position + 1) ?? ""
        let isQuery = ["SELECT", "WITH", "VALUES"].contains(first)
        frame.isExpression = !isQuery && !["INSERT", "UPDATE", "DELETE", "MERGE"].contains(first) && !isPunctuation("(", at: position + 1)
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
            if self.word(at: position - 1) != "DISTINCT", !frames[top].isExpression {
                frames[top].isInFrom = true
                frames[top].expectsSource = true
            }
        case "JOIN", "STRAIGHT_JOIN":
            frames[top].expectsSource = true
        case "INTO":
            position += 1
            readSource(orSkip: false, takesColumnList: true)
            return
        case "IN" where !isPunctuation("(", at: position + 1):
            // `x IN orders` reads the first column of a table.
            position += 1
            readSource(orSkip: false)
            return
        // `FOR UPDATE` locks and `ON DUPLICATE KEY UPDATE` names no table.
        case "UPDATE" where ["FOR", "KEY"].contains(self.word(at: position - 1)): break
        case "UPDATE":
            writes = true
            position += 1
            if self.word(at: position) == "OR" { position += 2 }
            while ["LOW_PRIORITY", "IGNORE"].contains(self.word(at: position)) { position += 1 }
            // `ON CONFLICT DO UPDATE SET` names no table.
            if self.word(at: position) != "SET" { readSource(orSkip: false, takesColumnList: true) }
            return
        case "INSERT", "DELETE":
            writes = true
        case "REPLACE":
            if !isPunctuation("(", at: position + 1) { writes = true }
        case "WITH":
            readCommonTables(depth: depth)
        case "SELECT", "WHERE", "GROUP", "ORDER", "HAVING", "WINDOW", "LIMIT", "SET", "RETURNING", "VALUES", "UNION",
            "INTERSECT", "EXCEPT":
            frames[top].isInFrom = false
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
        add(kind, name: name, alias: readAlias(), path: parts)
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

    /// Words that end a source where an alias without AS could stand.
    private static let wordsAfterSource: Set<String> = [
        "WHERE", "GROUP", "ORDER", "HAVING", "LIMIT", "WINDOW", "UNION", "INTERSECT", "EXCEPT", "ON", "USING",
        "JOIN", "LEFT", "RIGHT", "FULL", "INNER", "CROSS", "NATURAL", "SET", "VALUES", "SELECT", "WITH", "FROM",
        "DEFAULT", "INDEXED", "NOT", "RETURNING", "STRAIGHT_JOIN", "PARTITION", "USE", "FORCE", "IGNORE", "FOR", "LOCK",
    ]
}
