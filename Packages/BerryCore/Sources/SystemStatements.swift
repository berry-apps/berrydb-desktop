import BerryDriverKit

extension ListedStatementText {
    /// Whether `text` is of a kind that BerryDB sends in the background: it
    /// only reads the server's own tables or its settings, changes a setting of
    /// its session, asks for a plan without running the statement, or belongs
    /// to a transaction without doing work of its own. No server says which
    /// program sent a statement, and it counts the runs of all programs as one:
    /// https://www.postgresql.org/docs/current/pgstatstatements.html,
    /// https://dev.mysql.com/doc/refman/8.4/en/performance-schema-statement-summary-tables.html,
    /// https://learn.microsoft.com/en-us/sql/relational-databases/system-catalog-views/sys-query-store-query-transact-sql.
    /// So BerryDB's own are told by what they do, and those of other programs
    /// count as well. The comment with which BerryDB names its purpose on MySQL
    /// says nothing: the server counts statements that differ only in comments
    /// as one and keeps one run of them. Query Store has no statements of
    /// transactions, only those that read or change data
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/performance/monitoring-performance-by-using-the-query-store).
    static func isSystem(_ text: String, driver: DriverID) -> Bool {
        let read = SQLLexer.lex(text, driver: driver)
        let tokens = read.statements.flatMap(\.tokens)
        let words = tokens.map { $0.kind == .word ? $0.text(in: read.text).uppercased() : "" }
        guard let lead = words.first else { return false }
        if driver == .postgres, transactionLeads.contains(lead) { return words.dropFirst().first != "PREPARED" }
        switch lead {
        case "START": return words.filter { !$0.isEmpty } == ["START", "TRANSACTION", "READ", "ONLY"]
        case "COMMIT", "ROLLBACK", "SAVEPOINT", "RELEASE", "PREPARE", "EXECUTE", "DEALLOCATE":
            // On MySQL and MariaDB the time of a COMMIT includes the write of
            // the changes (`SQLCOM_COMMIT` in
            // https://github.com/mysql/mysql-server/blob/8.4/sql/sql_parse.cc),
            // so only BerryDB's own is one.
            if words.joined(separator: " ") == lead + TransactionDialect.ownEnding { return true }
            // PostgreSQL lists neither PREPARE nor EXECUTE for itself: it puts
            // the runs of the prepared statement under the text of the PREPARE
            // (`pgss_ProcessUtility` in
            // https://github.com/postgres/postgres/blob/REL_18_STABLE/contrib/pg_stat_statements/pg_stat_statements.c).
            if driver == .postgres { return false }
            // MySQL puts quotes around every name and keeps it.
            return tokens.contains { token in
                guard token.kind == .word || token.kind == .quotedIdentifier else { return false }
                let name = SQLStatementClassifier.unquoted(token.text(in: read.text))
                // A measured plan runs the statement of the person, under
                // another name (`streamPlan` in `MySQLDriverConnection`).
                return lead == "EXECUTE" ? name == "berrydb_plan" : name.hasPrefix("berrydb_")
            }
        case "KILL": return true
        case "SET":
            let second = words.dropFirst().first ?? ""
            // MariaDB runs any statement with a setting of its own
            // (https://mariadb.com/kb/en/set-statement/).
            if second == "STATEMENT", let end = words.firstIndex(of: "FOR") {
                return isSystem(String(read.text.unicodeScalars[tokens[end].range.upperBound...]), driver: driver)
            }
            // These write an account and check rows that were written.
            if ["PASSWORD", "CONSTRAINTS"].contains(second) { return false }
            let names = SystemTables(tokens: tokens, words: words, text: read.text, driver: driver)
            // `SET @a = (SELECT …)`.
            let isRead = words.contains("SELECT") || words.contains("TABLE")
            return isRead ? names.areAllThatIsRead : names.areAllThatIsCalled
        case "SHOW", "USE": return true
        // On MySQL RESET empties logs of the server.
        case "RESET", "DISCARD": return driver == .postgres
        // PostgreSQL takes both spellings.
        case "EXPLAIN": return !words.contains("ANALYZE") && !words.contains("ANALYSE")
        case "DO" where driver == .mysql, "SELECT", "WITH":
            return asksForColumns(words) || SystemTables(tokens: tokens, words: words, text: read.text, driver: driver).areAllThatIsRead
        default: return false
        }
    }

    /// The statements of a transaction, and the end of a prepared one. What
    /// PostgreSQL counts for them is no work: COMMIT and the others only note
    /// what is to be done, and the server does it after the count
    /// (`EndTransactionBlock` in
    /// https://github.com/postgres/postgres/blob/REL_18_STABLE/src/backend/access/transam/xact.c).
    /// COMMIT PREPARED does its work at once. From 17 on the names of savepoints
    /// and prepared statements are placeholders
    /// (https://www.postgresql.org/docs/17/release-17.html).
    private static let transactionLeads: Set<String> = [
        "BEGIN", "START", "COMMIT", "END", "ROLLBACK", "ABORT", "SAVEPOINT", "RELEASE", "DEALLOCATE",
    ]

    /// Whether it is the question for the columns of a query that BerryDB sends
    /// before it on PostgreSQL. It takes no rows.
    private static func asksForColumns(_ words: [String]) -> Bool {
        guard let name = words.lastIndex(of: "BERRYDB_ROWS"), name + 1 < words.count else { return false }
        // The number is one token, `$1` two.
        return words[name + 1] == "LIMIT" && words.count <= name + 4
    }
}

/// The schemas and tables that a server makes itself. Every name is in the
/// form of `spelled`.
struct ServerNames {
    let driver: DriverID

    /// The schemas that the server makes, by engine. One of these names can be
    /// a person's on another engine.
    private static let schemas: [DriverID: Set<String>] = [
        .postgres: ["PG_CATALOG", "INFORMATION_SCHEMA"],
        .mysql: ["MYSQL", "SYS", "PERFORMANCE_SCHEMA", "INFORMATION_SCHEMA"],
        .sqlserver: ["SYS", "INFORMATION_SCHEMA"],
    ]
    /// The tables of `pg_catalog` that BerryDB reads without the schema.
    /// PostgreSQL looks there first
    /// (https://www.postgresql.org/docs/current/ddl-schemas.html#DDL-SCHEMAS-CATALOG).
    /// It keeps `pg_` for its schemas only, so a person's table can begin with
    /// it.
    private static let catalogTables: Set<String> = [
        "PG_AM", "PG_ATTRDEF", "PG_ATTRIBUTE", "PG_AUTH_MEMBERS", "PG_CAST", "PG_CLASS", "PG_COLLATION", "PG_CONSTRAINT", "PG_CONVERSION",
        "PG_DATABASE", "PG_DEFAULT_ACL", "PG_DEPEND", "PG_DESCRIPTION", "PG_ENUM", "PG_EVENT_TRIGGER", "PG_EXTENSION",
        "PG_FOREIGN_DATA_WRAPPER", "PG_FOREIGN_SERVER", "PG_INDEX", "PG_INHERITS", "PG_LANGUAGE", "PG_LARGEOBJECT_METADATA", "PG_LOCKS",
        "PG_NAMESPACE", "PG_OPCLASS", "PG_OPERATOR", "PG_POLICY", "PG_PREPARED_STATEMENTS", "PG_PREPARED_XACTS", "PG_PROC",
        "PG_PUBLICATION", "PG_RANGE", "PG_REWRITE", "PG_ROLES", "PG_SEQUENCE", "PG_SETTINGS", "PG_STATISTIC_EXT", "PG_STAT_ACTIVITY",
        "PG_STAT_DATABASE", "PG_STAT_PROGRESS_ANALYZE", "PG_STAT_PROGRESS_BASEBACKUP", "PG_STAT_PROGRESS_CLUSTER",
        "PG_STAT_PROGRESS_COPY", "PG_STAT_PROGRESS_CREATE_INDEX", "PG_STAT_PROGRESS_VACUUM", "PG_STAT_REPLICATION",
        "PG_STAT_USER_INDEXES", "PG_STAT_USER_TABLES", "PG_SUBSCRIPTION", "PG_TABLESPACE", "PG_TRANSFORM", "PG_TRIGGER", "PG_TS_CONFIG",
        "PG_TS_DICT", "PG_TS_PARSER", "PG_TS_TEMPLATE", "PG_TYPE", "PG_USER_MAPPINGS",
    ]

    /// PostgreSQL has capitals in no name of its own, and `"Orders"` is not
    /// `orders`. The quotes keep such a name apart from every word.
    /// - Parameter name: without its quotes. On PostgreSQL a word without
    ///   quotes is in lower case already, as the server reads it.
    func spelled(_ name: String) -> String {
        driver == .postgres && name != name.lowercased() ? "\"\(name)\"" : name.uppercased()
    }

    func isSchema(_ name: String) -> Bool { Self.schemas[driver]?.contains(name) == true }

    /// - Parameter path: the parts of the name, the one of the table last.
    func isTable(_ path: [String]) -> Bool {
        guard let last = path.last else { return false }
        if path.count > 1 { return isSchema(path[path.count - 2]) }
        // A name for no table
        // (https://dev.mysql.com/doc/refman/8.4/en/select.html,
        // https://mariadb.com/docs/server/reference/sql-statements/data-manipulation/selecting-data/dual).
        if driver == .mysql { return last == "DUAL" }
        return driver == .postgres && Self.catalogTables.contains(last)
    }
}

/// The tables and functions that a query names.
private struct SystemTables {
    let tokens: [SQLToken]
    let words: [String]
    let text: String
    let driver: DriverID

    private static let changes: Set<String> = ["INSERT", "UPDATE", "DELETE", "MERGE", "INTO"]
    /// `FROM` belongs to the call in these.
    private static let calls: Set<String> = ["EXTRACT", "SUBSTRING", "TRIM", "OVERLAY"]
    private static let ends: Set<String> = [
        "WHERE", "GROUP", "ORDER", "HAVING", "LIMIT", "UNION", "EXCEPT", "INTERSECT", "WINDOW", "SELECT", "OFFSET", "FETCH", "FOR",
    ]

    var areAllThatIsRead: Bool {
        guard Self.changes.isDisjoint(with: words), !usesSequence else { return false }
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
            // `TABLE orders` is short for `SELECT * FROM orders`.
            case "JOIN", "STRAIGHT_JOIN", "APPLY", "TABLE": break
            case let word where Self.ends.contains(word):
                lists[depth] = false
                continue
            default:
                if tokens[index].kind == .punctuation(")") { lists[depth + 1] = false }
                guard tokens[index].kind == .punctuation(","), lists[depth] == true else { continue }
            }
            var name = index + 1
            while name < tokens.count {
                // `FROM (a, b)` is a list as well.
                if tokens[name].kind == .punctuation("(") {
                    lists[tokens[name].depth + 1] = true
                } else if !["LATERAL", "ONLY"].contains(words[name]) {
                    break
                }
                name += 1
            }
            guard name < tokens.count else { return false }
            // The tables of a subquery are met on the way.
            if tokens[name].depth > depth, ["SELECT", "WITH", "VALUES", "TABLE"].contains(words[name]) {
                lists[tokens[name].depth] = false
                continue
            }
            let path = parts(at: name)
            let end = name + path.count * 2 - 1
            // `unnest(…)`, which is looked at as a call. On SQL Server
            // `orders (NOLOCK)` is a table.
            if driver != .sqlserver, !path.isEmpty, end < tokens.count, tokens[end].kind == .punctuation("(") { continue }
            let known = path.count == 1 ? own[path[0]] : nil
            guard isSystem(path) || known.map({ $0 <= index }) == true else { return false }
            tables += 1
        }
        guard tables > 0 else {
            // Such as `SELECT version()`. On SQL Server only a function of the
            // user has a schema in front.
            if driver == .sqlserver { return allCalls { isServers($0, namesOfWith: own) } }
            let names = Set(tokens.indices.compactMap { name(at: $0) })
            if Self.ownQuestions.contains(where: { $0.isSubset(of: names) }) { return areAllThatIsCalled }
            return allCalls { index in
                // With the schema of a person in front it is a function of theirs.
                isAlias(index) || Self.sessionFunctions.contains(name(at: index) ?? "") && isServers(index, namesOfWith: own)
            }
        }
        return allCalls { isServers($0, namesOfWith: own) }
    }

    /// The same for a statement that reads no table.
    var areAllThatIsCalled: Bool {
        Self.changes.isDisjoint(with: words) && !usesSequence && allCalls { isServers($0, namesOfWith: [:]) }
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
        case .word: return words[index]
        case .quotedIdentifier:
            return server.spelled(SQLStatementClassifier.unquoted(tokens[index].text(in: text)))
        default: return nil
        }
    }

    private func isSystem(_ parts: [String]) -> Bool {
        server.isTable(parts) || parts.count > 1 && isRecord(parts[parts.count - 1])
    }

    private var server: ServerNames { ServerNames(driver: driver) }

    /// Whether `table` is the record that the list of statements itself comes
    /// from. The extension is in a schema of the person, so only BerryDB's own
    /// read counts, told by two names it gives its columns
    /// (`PostgresDialect.statementStatistics`).
    private func isRecord(_ table: String) -> Bool {
        driver == .postgres && ["PG_STAT_STATEMENTS", "PG_STAT_STATEMENTS_INFO"].contains(table)
            && words.contains("ROW_TOTAL") && words.contains("ENTRIES")
    }

    private func isInCall(_ index: Int) -> Bool {
        let depth = tokens[index].depth
        guard depth > 0, let open = tokens[..<index].lastIndex(where: { $0.kind == .punctuation("(") && $0.depth == depth - 1 }), open > 0
        else { return false }
        return Self.calls.contains(words[open - 1])
    }

    /// The names in `WITH a AS (`, `, b (c, d) AS (`, also in a subquery, and
    /// from which token on each stands for its query. Before that it is a
    /// table: `WITH orders AS (SELECT * FROM orders)` reads one, unless the
    /// query is recursive (https://www.postgresql.org/docs/current/sql-select.html).
    private var namesOfWith: [String: Int] {
        guard words.contains("WITH") else { return [:] }
        // SQL Server has no word for a recursive one.
        let isRecursive = driver == .sqlserver || words.contains("RECURSIVE")
        var names: [String: Int] = [:]
        for index in tokens.indices.dropFirst() {
            guard words[index - 1] == "WITH" || words[index - 1] == "RECURSIVE" || tokens[index - 1].kind == .punctuation(","),
                  let query = name(at: index)
            else { continue }
            var next = index + 1
            if let close = end(ofParenthesisAt: next) { next = close + 1 }
            guard next < tokens.count, words[next] == "AS" else { continue }
            next += 1
            while next < tokens.count, ["NOT", "MATERIALIZED"].contains(words[next]) { next += 1 }
            guard let close = end(ofParenthesisAt: next) else { continue }
            names[query] = max(names[query] ?? 0, isRecursive ? index : close)
        }
        return names
    }

    /// Nil when no parenthesis opens at `open`.
    private func end(ofParenthesisAt open: Int) -> Int? {
        guard open < tokens.count, tokens[open].kind == .punctuation("(") else { return nil }
        let depth = tokens[open].depth
        return tokens[open...].firstIndex { $0.kind == .punctuation(")") && $0.depth == depth }
    }

    // MARK: Calls

    private static let sequences: Set<String> = ["NEXTVAL", "CURRVAL", "LASTVAL", "SETVAL"]

    /// Also without a parenthesis: `NEXT VALUE FOR orders` on SQL Server and
    /// MariaDB, and `orders.NEXTVAL` on MariaDB. Applications ask for a number
    /// with each new row.
    private var usesSequence: Bool {
        tokens.indices.contains { index in
            if let word = name(at: index), Self.sequences.contains(word) { return true }
            guard words[index] == "VALUE", index > 0, index + 1 < tokens.count else { return false }
            return ["NEXT", "PREVIOUS"].contains(words[index - 1]) && words[index + 1] == "FOR"
        }
    }

    /// The words BerryDB puts before a parenthesis where it reads no table.
    private static let sessionFunctions: Set<String> = [
        "VERSION", "CURRENT_SETTING", "SET_CONFIG", "CURRENT_DATABASE", "CURRENT_SCHEMA", "CURRENT_SCHEMAS", "DATABASE", "USER",
        "CURRENT_USER", "CURRENT_ROLE", "CONNECTION_ID", "PG_BACKEND_PID", "PG_HAS_ROLE", "ARRAY_TO_STRING", "XACT_STATE", "DB_NAME",
        "DB_ID", "SUSER_SNAME", "SERVERPROPERTY", "HAS_PERMS_BY_NAME", "ROWCOUNT_BIG", "COL_LENGTH", "OBJECT_ID", "PARSENAME", "CONVERT",
        "CAST", "COALESCE", "VARCHAR", "SELECT", "IN", "FROM", "WHERE", "AND", "OR", "NOT", "WHEN", "EXISTS", "VALUES", "UNNEST",
        "PG_CANCEL_BACKEND", "PG_TERMINATE_BACKEND", "PG_GET_SERIAL_SEQUENCE", "LAST_INSERT_ID",
    ]
    /// Names in the questions of BerryDB that only calculate: how many digits
    /// `money` has on PostgreSQL, and which times come twice on MySQL.
    private static let ownQuestions: [Set<String>] = [
        ["GENERATE_SERIES", "PLACE", "MONEY"], ["FROM_UNIXTIME", "MOMENT", "SHOWN"],
    ]
    /// Functions of PostgreSQL that it calls beside the system tables and that
    /// `ValueMaskWords` does not have.
    private static let catalogFunctions: Set<String> = [
        "ACLDEFAULT", "ACLEXPLODE", "CARDINALITY", "CHR", "CLOCK_TIMESTAMP", "FORMAT_TYPE", "HAS_ANY_COLUMN_PRIVILEGE",
        "HAS_COLUMN_PRIVILEGE", "HAS_DATABASE_PRIVILEGE", "HAS_FUNCTION_PRIVILEGE", "HAS_SCHEMA_PRIVILEGE", "HAS_SEQUENCE_PRIVILEGE",
        "HAS_TABLE_PRIVILEGE", "HOST", "JSONB_ARRAY_ELEMENTS_TEXT", "JSONB_TYPEOF", "OBJ_DESCRIPTION", "PG_BLOCKING_PIDS",
        "PG_DESCRIBE_OBJECT", "PG_GET_CONSTRAINTDEF", "PG_GET_EXPR", "PG_GET_FUNCTION_IDENTITY_ARGUMENTS", "PG_GET_FUNCTIONDEF",
        "PG_GET_INDEXDEF", "PG_GET_PARTKEYDEF", "PG_GET_RULEDEF", "PG_GET_STATISTICSOBJDEF", "PG_GET_TRIGGERDEF", "PG_GET_USERBYID",
        "PG_GET_VIEWDEF", "PG_IDENTIFY_OBJECT", "PG_RELATION_SIZE", "PG_STAT_GET_LIVE_TUPLES", "PG_TOTAL_RELATION_SIZE", "QUOTE_IDENT",
        "QUOTE_LITERAL", "ROW_SECURITY_ACTIVE",
    ]
    /// Keywords, types and built-in functions, by engine.
    private static let knownWords: [DriverID: Set<String>] = {
        var known: [DriverID: Set<String>] = [:]
        for driver in [DriverID.postgres, .mysql] {
            let words = ValueMaskWords.words(of: .sql(driver)).map { $0.uppercased() }
            known[driver] = sessionFunctions.union(driver == .postgres ? catalogFunctions : []).union(words)
        }
        return known
    }()

    /// Whether `isAllowed` holds for each name with a parenthesis behind it.
    /// A function called without one, as in `(1).pg_sleep`, is not allowed.
    private func allCalls(are isAllowed: (_ name: Int) -> Bool) -> Bool {
        func written(_ index: Int) -> String { tokens[index].text(in: text) }
        guard !SQLCallNotation.hasEscapedName(tokens, driver: driver, text: written),
              SQLCallNotation.listedFields(tokens, driver: driver, text: written).isEmpty
        else { return false }
        return tokens.indices.dropFirst().allSatisfy { index in
            guard tokens[index].kind == .punctuation("("), name(at: index - 1) != nil else { return true }
            return isAllowed(index - 1)
        }
    }

    /// Whether the parenthesis behind the name at `index` holds the columns of
    /// an alias.
    private func isAlias(_ index: Int) -> Bool {
        index > 0 && (["AS", "ORDINALITY"].contains(words[index - 1]) || tokens[index - 1].kind == .punctuation(")"))
    }

    /// Whether the name at `index` is no function of the user, whose time is
    /// not the server's, and none that waits or changes something, such as
    /// `pg_advisory_lock`, for which an application can wait long.
    private func isServers(_ index: Int, namesOfWith own: [String: Int]) -> Bool {
        guard let called = name(at: index) else { return true }
        if SQLReadProof.isSideEffectFunction(called), !Self.sessionFunctions.contains(called) { return false }
        guard index > 0 else { return true }
        if index > 1, tokens[index - 1].kind == .punctuation("."), let schema = name(at: index - 2) {
            return server.isSchema(schema)
        }
        if isAlias(index) || own[called] != nil { return true }
        // A function of the user has its schema in front on SQL Server
        // (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-function-transact-sql).
        guard driver != .sqlserver else { return true }
        return Self.knownWords[driver]?.contains(called) == true
    }
}
