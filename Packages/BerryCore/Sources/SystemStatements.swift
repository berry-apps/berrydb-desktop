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
    /// no longer told from others there. The comment with which BerryDB names
    /// its purpose on MySQL says nothing: the server counts statements that
    /// differ only in comments as one and keeps one run of them.
    static func isSystem(_ text: String, driver: DriverID) -> Bool {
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
                if tokens[index].kind == .punctuation(")") { lists[depth + 1] = false }
                guard tokens[index].kind == .punctuation(","), lists[depth] == true else { continue }
            }
            var name = index + 1
            while name < tokens.count, ["LATERAL", "ONLY"].contains(words[name]) { name += 1 }
            guard name < tokens.count else { return false }
            // The tables of a subquery are met on the way.
            if tokens[name].kind == .punctuation("(") { continue }
            let path = parts(at: name)
            let end = name + path.count * 2 - 1
            // `unnest(…)`, which is looked at as a call. On SQL Server
            // `orders (NOLOCK)` is a table.
            if driver != .sqlserver, !path.isEmpty, end < tokens.count, tokens[end].kind == .punctuation("(") { continue }
            guard isSystem(path) || path.count == 1 && own.contains(path[0]) else { return false }
            tables += 1
        }
        guard tables > 0 else {
            // Such as `SELECT version()`.
            return allCalls { Self.sessionFunctions.contains(name(at: $0) ?? "") }
        }
        return allCalls { isServers($0, namesOfWith: own) }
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

    /// `WITH a AS (`, `, b (c, d) AS (`.
    private var namesOfWith: Set<String> {
        guard words.first == "WITH" else { return [] }
        return Set(tokens.indices.dropFirst().compactMap { index in
            guard words[index - 1] == "WITH" || words[index - 1] == "RECURSIVE" || tokens[index - 1].kind == .punctuation(",")
            else { return nil }
            var next = index + 1
            if next < tokens.count, tokens[next].kind == .punctuation("(") {
                let depth = tokens[next].depth
                guard let close = tokens[next...].firstIndex(where: { $0.kind == .punctuation(")") && $0.depth == depth }) else { return nil }
                next = close + 1
            }
            guard next + 1 < tokens.count, words[next] == "AS" else { return nil }
            let isQuery = tokens[next + 1].kind == .punctuation("(") || ["NOT", "MATERIALIZED"].contains(words[next + 1])
            return isQuery ? name(at: index) : nil
        })
    }

    // MARK: Calls

    /// The words BerryDB puts before a parenthesis where it reads no table.
    private static let sessionFunctions: Set<String> = [
        "VERSION", "CURRENT_SETTING", "SET_CONFIG", "CURRENT_DATABASE", "CURRENT_SCHEMA", "CURRENT_SCHEMAS", "DATABASE", "USER",
        "CURRENT_USER", "CURRENT_ROLE", "CONNECTION_ID", "PG_BACKEND_PID", "PG_HAS_ROLE", "ARRAY_TO_STRING", "XACT_STATE", "DB_NAME",
        "DB_ID", "SUSER_SNAME", "SERVERPROPERTY", "HAS_PERMS_BY_NAME", "ROWCOUNT_BIG", "COL_LENGTH", "OBJECT_ID", "PARSENAME", "CONVERT",
        "CAST", "COALESCE", "VARCHAR", "SELECT", "IN",
    ]
    /// Functions of PostgreSQL that it calls beside the system tables and that
    /// `ValueMaskWords` does not have.
    private static let catalogFunctions: Set<String> = [
        "ACLDEFAULT", "ACLEXPLODE", "CARDINALITY", "CHR", "CLOCK_TIMESTAMP", "FORMAT_TYPE", "HAS_ANY_COLUMN_PRIVILEGE",
        "HAS_COLUMN_PRIVILEGE", "HAS_DATABASE_PRIVILEGE", "HAS_FUNCTION_PRIVILEGE", "HAS_SCHEMA_PRIVILEGE", "HAS_SEQUENCE_PRIVILEGE",
        "HAS_TABLE_PRIVILEGE", "HOST", "JSONB_ARRAY_ELEMENTS_TEXT", "JSONB_TYPEOF", "OBJ_DESCRIPTION", "QUOTE_IDENT", "QUOTE_LITERAL",
        "ROW_SECURITY_ACTIVE",
    ]
    /// Keywords, types and built-in functions, by engine.
    private static let knownWords: [DriverID: Set<String>] = {
        var known: [DriverID: Set<String>] = [:]
        for driver in [DriverID.postgres, .mysql] {
            let words = ValueMaskWords.words(of: .sql(driver)).map { $0.uppercased() }
            known[driver] = sessionFunctions.union(catalogFunctions).union(words)
        }
        return known
    }()

    /// Whether `isAllowed` holds for each name with a parenthesis behind it.
    private func allCalls(are isAllowed: (_ name: Int) -> Bool) -> Bool {
        tokens.indices.dropFirst().allSatisfy { index in
            guard tokens[index].kind == .punctuation("("), name(at: index - 1) != nil else { return true }
            return isAllowed(index - 1)
        }
    }

    /// Whether the name at `index` is no function of the user, whose time is
    /// not the server's, and none that waits or changes something, such as
    /// `pg_advisory_lock`, for which an application can wait long.
    private func isServers(_ index: Int, namesOfWith own: Set<String>) -> Bool {
        guard let called = name(at: index) else { return true }
        if SQLReadProof.isSideEffectFunction(called), called != "SET_CONFIG" { return false }
        guard index > 0 else { return true }
        if index > 1, tokens[index - 1].kind == .punctuation("."), let schema = name(at: index - 2) {
            return Self.schemas.contains(schema)
        }
        // The columns of an alias.
        if ["AS", "ORDINALITY"].contains(words[index - 1]) || tokens[index - 1].kind == .punctuation(")") || own.contains(called) {
            return true
        }
        // A function of the user has its schema in front on SQL Server
        // (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-function-transact-sql).
        guard driver != .sqlserver, !called.hasPrefix("PG_") else { return true }
        return Self.knownWords[driver]?.contains(called) == true
    }
}
