import BerryDriverKit

extension ListedStatementText {
    /// Whether `text` only reads the server's own tables or its settings,
    /// changes a setting of its session, asks for a plan without running the
    /// statement, or opens a transaction as BerryDB does for its reads. A
    /// server does not record which program sent a statement, so BerryDB's own
    /// are told by what they do, and those of other tools for servers count as
    /// well. In doubt it is not one: every client sends COMMIT and ROLLBACK,
    /// and the time of a COMMIT can matter. From 17 on PostgreSQL puts a
    /// placeholder for the name of a savepoint
    /// (https://www.postgresql.org/docs/17/release-17.html), so BerryDB's are
    /// no longer told from others there. `sample` is a run of the statement
    /// with its comments.
    static func isSystem(_ text: String, sample: String? = nil, driver: DriverID) -> Bool {
        if (sample ?? text).hasPrefix(ownComment) { return true }
        let read = SQLLexer.lex(text, driver: driver)
        let tokens = read.statements.flatMap(\.tokens)
        let words = tokens.map { $0.kind == .word ? $0.text(in: read.text).uppercased() : "" }
        switch words.first {
        case "BEGIN", "START":
            let own = [["BEGIN", "READ", "ONLY"], ["START", "TRANSACTION", "READ", "ONLY"]]
            return own.contains(words.filter { !$0.isEmpty })
        case "SAVEPOINT", "RELEASE", "ROLLBACK", "DEALLOCATE":
            // MySQL puts quotes around every name.
            guard let name = tokens.last(where: { $0.kind == .word || $0.kind == .quotedIdentifier }) else { return false }
            return SQLStatementClassifier.unquoted(name.text(in: read.text)).hasPrefix("berrydb_")
        case "SET":
            // `SET @a = (SELECT …)`, and `SET STATEMENT … FOR SELECT …` on
            // MariaDB.
            guard words.contains("SELECT") || !SystemTables.changes.isDisjoint(with: words) else { return true }
            return SystemTables(tokens: tokens, words: words, text: read.text, driver: driver).areAllThatIsRead
        case "RESET", "SHOW", "USE", "DISCARD": return true
        case "EXPLAIN": return !words.prefix(12).contains("ANALYZE")
        case "SELECT", "WITH": return SystemTables(tokens: tokens, words: words, text: read.text, driver: driver).areAllThatIsRead
        default: return false
        }
    }

    /// How the comment begins with which a connection of BerryDB's own names
    /// its purpose on MySQL (`OwnSessionRole.applicationName`).
    private static let ownComment = "/* BerryDB "
}

/// The tables and functions that a query names.
private struct SystemTables {
    let tokens: [SQLToken]
    let words: [String]
    let text: String
    let driver: DriverID

    static let changes: Set<String> = ["INSERT", "UPDATE", "DELETE", "MERGE", "INTO"]
    /// `FROM` belongs to the call in these.
    private static let calls: Set<String> = ["EXTRACT", "SUBSTRING", "TRIM", "OVERLAY"]
    private static let ends: Set<String> = [
        "WHERE", "GROUP", "ORDER", "HAVING", "LIMIT", "UNION", "EXCEPT", "INTERSECT", "ON", "WINDOW", "SELECT", "OFFSET", "FETCH", "FOR",
    ]
    private static let schemas: Set<String> = ["PG_CATALOG", "INFORMATION_SCHEMA", "PERFORMANCE_SCHEMA", "MYSQL", "SYS"]

    var areAllThatIsRead: Bool {
        guard Self.changes.isDisjoint(with: words) else { return false }
        let own = namesOfWith
        /// By depth, whether a list of tables goes on there.
        var lists: [Int: Bool] = [:]
        var tables = 0
        for index in tokens.indices {
            let depth = tokens[index].depth
            switch words[index] {
            case "FROM":
                if isInCall(index) || index > 0 && words[index - 1] == "DISTINCT" { continue }
                lists[depth] = true
            case "JOIN", "APPLY": break
            case let word where Self.ends.contains(word):
                lists[depth] = false
                continue
            default:
                guard tokens[index].kind == .punctuation(","), lists[depth] == true else { continue }
            }
            var name = index + 1
            while name < tokens.count, ["LATERAL", "ONLY"].contains(words[name]) { name += 1 }
            guard name < tokens.count else { return false }
            // The tables of a subquery are met on the way.
            if tokens[name].kind == .punctuation("(") { continue }
            let parts = parts(at: name)
            guard isSystem(parts) || parts.count == 1 && own.contains(parts[0]) else { return false }
            tables += 1
        }
        return tables > 0 || callsServerOnly
    }

    /// The upper-case parts of `a.b.c`.
    private func parts(at start: Int) -> [String] {
        var parts: [String] = [], index = start
        while index < tokens.count, let part = name(at: index) {
            parts.append(part)
            guard index + 1 < tokens.count, tokens[index + 1].kind == .punctuation(".") else { break }
            index += 2
        }
        return parts
    }

    private func name(at index: Int) -> String? {
        switch tokens[index].kind {
        case .word: words[index]
        case .quotedIdentifier: SQLStatementClassifier.unquoted(tokens[index].text(in: text)).uppercased()
        default: nil
        }
    }

    private func isSystem(_ parts: [String]) -> Bool {
        guard let last = parts.last else { return false }
        if parts.dropLast().contains(where: Self.schemas.contains) { return true }
        return driver == .postgres && last.hasPrefix("PG_")
    }

    private func isInCall(_ index: Int) -> Bool {
        let depth = tokens[index].depth
        guard depth > 0, let open = tokens[..<index].lastIndex(where: { $0.kind == .punctuation("(") && $0.depth == depth - 1 }), open > 0
        else { return false }
        return Self.calls.contains(words[open - 1])
    }

    /// `WITH a AS (`, `, b AS (`.
    private var namesOfWith: Set<String> {
        guard words.first == "WITH" else { return [] }
        return Set(tokens.indices.dropFirst().compactMap { index in
            guard index + 1 < tokens.count, words[index + 1] == "AS" || tokens[index + 1].kind == .punctuation("("),
                  words[index - 1] == "WITH" || words[index - 1] == "RECURSIVE" || tokens[index - 1].kind == .punctuation(",")
            else { return nil }
            return name(at: index)
        })
    }

    /// A query without a table, such as `SELECT version()`. One that calls a
    /// function of the user is not one of these.
    private var callsServerOnly: Bool {
        let functions: Set = [
            "VERSION", "CURRENT_SETTING", "SET_CONFIG", "CURRENT_DATABASE", "CURRENT_SCHEMA", "CURRENT_SCHEMAS", "DATABASE", "USER",
            "CURRENT_USER", "CONNECTION_ID", "XACT_STATE", "DB_NAME", "DB_ID", "SUSER_SNAME", "SERVERPROPERTY", "CONVERT", "CAST", "COALESCE",
        ]
        return tokens.indices.allSatisfy { index in
            guard tokens[index].kind == .punctuation("("), index > 0, tokens[index - 1].kind == .word else { return true }
            return functions.contains(words[index - 1]) || words[index - 1].hasPrefix("PG_") || words[index - 1] == "SELECT"
        }
    }
}
