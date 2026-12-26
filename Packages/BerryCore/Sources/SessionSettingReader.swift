import BerryDriverKit
import Foundation

/// Reads which settings a statement changes for the rest of its session, so
/// that the user can be told by name what a lost connection took with it.
///
/// This is another question than whether a query plan depends on the setting
/// (`SessionStateTracker.Effect.changesSettings`): nearly no plan depends on
/// SQL Server's XACT_ABORT, and a transaction without it saves half of its
/// work. T-SQL is read by `TransactSQLSessionReader`. A setting changed by a
/// function or a procedure of the user's is missed.
struct SessionSettingReader {
    private let statement: String
    private let tokens: [SQLToken]
    /// The uppercased text of each word token, nil for every other kind.
    private let words: [String?]

    private init(_ statement: String, driver: DriverID?) {
        self.statement = statement
        let all = SQLLexer.lex(statement, driver: driver).statements.first?.tokens ?? []
        tokens = all.last?.kind == .punctuation(";") ? Array(all.dropLast()) : all
        words = tokens.map { $0.kind == .word ? $0.text(in: statement).uppercased() : nil }
    }

    /// Settings that cannot change what a statement writes: how long it may
    /// take, how much memory it gets, how it is planned, and what is reported
    /// of it.
    private static let harmless: Set<String> = [
        // PostgreSQL
        "statement_timeout", "lock_timeout", "transaction_timeout", "idle_in_transaction_session_timeout",
        "idle_session_timeout", "work_mem", "maintenance_work_mem", "temp_buffers", "hash_mem_multiplier",
        "effective_cache_size", "random_page_cost", "seq_page_cost", "plan_cache_mode", "application_name",
        "client_min_messages", "extra_float_digits", "bytea_output", "join_collapse_limit", "from_collapse_limit",
        "default_statistics_target", "effective_io_concurrency", "maintenance_io_concurrency", "constraint_exclusion",
        "cursor_tuple_fraction", "temp_file_limit", "logical_decoding_work_mem",
        // How safely a commit is stored, not what it stores.
        "synchronous_commit",
        // MySQL and MariaDB
        "wait_timeout", "interactive_timeout", "net_read_timeout", "net_write_timeout", "lock_wait_timeout",
        "innodb_lock_wait_timeout", "max_execution_time", "max_statement_time", "long_query_time",
        "sort_buffer_size", "join_buffer_size", "read_buffer_size", "read_rnd_buffer_size", "tmp_table_size",
        "max_heap_table_size", "eq_range_index_dive_limit", "range_optimizer_max_mem_size", "bulk_insert_buffer_size",
        "information_schema_stats_expiry", "sql_notes", "net_retry_count",
        // SQL Server
        "nocount", "deadlock_priority", "forceplan", "textsize", "query_governor_cost_limit",
    ]
    private static let harmlessPrefixes = [
        "enable_", "jit", "geqo", "log_", "track_", "max_parallel_", "auto_explain.", "optimizer_", "profiling",
        "statistics ", "cpu_", "parallel_", "min_parallel_", "vacuum_cost_", "tcp_", "debug_print_",
    ]

    /// Whether the next statement can write something else, or somewhere
    /// else, without this setting. One that nobody has looked at counts: a
    /// setting of the user's own such as `app.tenant` can decide in a policy
    /// which rows a DELETE reaches.
    ///
    /// A MySQL variable counts as well: it is NULL on the new connection, and
    /// an UPDATE would write that. One such as `@OLD_SQL_MODE` is where a
    /// script keeps a setting.
    static func decidesWrites(_ name: String) -> Bool {
        let name = name.lowercased()
        if name.hasPrefix("@") { return !name.hasPrefix("@old_") }
        return !harmless.contains(name) && !harmlessPrefixes.contains { name.hasPrefix($0) }
    }

    /// Whether `sql` does nothing but set. T-SQL needs no `;` between two
    /// statements, so there every word that can start one counts.
    static func onlySets(_ sql: String, driver: DriverID) -> Bool {
        SQLLexer.lex(sql, driver: driver).statements.allSatisfy { statement in
            let words = statement.tokens.filter { $0.kind == .word }.map { $0.text(in: sql).uppercased() }
            guard words.first == "SET" else { return false }
            guard driver == .sqlserver else { return true }
            return words.allSatisfy { $0 == "SET" || !StatementBoundaryScanner.transactSQLStatementStarters.contains($0) }
        }
    }

    private static let readOnly = "TRANSACTION READ ONLY"
    static let isolationLevel = "TRANSACTION ISOLATION LEVEL"
    /// MySQL's SET NAMES.
    static let characterSet = "names"
    /// The names under which a backup that BerryDB made keeps the settings
    /// of the session that restores it.
    private static let keptOnMySQL = "@berry_"
    private static let keptOnPostgres = "berrydb."

    /// `lead` are the first words of `statement`. Most statements are told
    /// from them alone, however long they are.
    static func effects(of statement: String, lead: [String], driver: DriverID?) -> [SessionStateTracker.Effect] {
        switch lead.first {
        case "SET":
            let reader = SessionSettingReader(statement, driver: driver)
            return driver == .mysql ? reader.mySQLSet() : reader.postgresSet()
        case "RESET" where driver != .mysql:
            return SessionSettingReader(statement, driver: driver).postgresReset()
        case "SELECT", "WITH", "DO", "CALL":
            guard mayCallForState(statement, driver: driver) else { return [] }
            return SessionSettingReader(statement, driver: driver).calls(driver: driver)
        default:
            return []
        }
    }

    private static func mayCallForState(_ statement: String, driver: DriverID?) -> Bool {
        let signs = driver == .mysql ? ["get_lock", "@"] : ["set_config", "advisory_lock"]
        return signs.contains { statement.range(of: $0, options: .caseInsensitive) != nil }
    }

    // MARK: PostgreSQL

    /// https://www.postgresql.org/docs/current/sql-set.html. One setting for
    /// each SET: a comma separates the values of a list.
    private func postgresSet() -> [SessionStateTracker.Effect] {
        var next = 1
        if word(at: next) == "SESSION" {
            if word(at: next + 1) == "CHARACTERISTICS" { return transactionModes(from: next + 2) }
            if word(at: next + 1) != "AUTHORIZATION" { next += 1 }
        }
        switch word(at: next) {
        // Both last until their transaction ends.
        case "LOCAL", "TRANSACTION", "CONSTRAINTS": return []
        case "SESSION": return [change("session authorization", isReset: word(at: next + 2) == "DEFAULT")]
        case "ROLE": return [change("role", isReset: word(at: next + 1) == "NONE")]
        case "SCHEMA": return [change("search_path", isReset: word(at: next + 1) == "DEFAULT")]
        case "NAMES": return [change("client_encoding", isReset: word(at: next + 1) == "DEFAULT")]
        case "TIME" where word(at: next + 1) == "ZONE":
            let value = word(at: next + 2)
            return [change("timezone", isReset: value == "DEFAULT" || value == "LOCAL")]
        default: break
        }
        guard let setting = dottedName(at: next) else { return [] }
        // The value follows a TO or a =.
        return [change(setting.name.lowercased(), isReset: word(at: setting.end + 1) == "DEFAULT")]
    }

    private func postgresReset() -> [SessionStateTracker.Effect] {
        switch word(at: 1) {
        case "ALL": return [.forgetsSettings]
        case "SESSION": return [.forgetsSetting("session authorization")]
        case "TIME": return [.forgetsSetting("timezone")]
        default:
            guard let setting = dottedName(at: 1) else { return [] }
            return [.forgetsSetting(setting.name.lowercased())]
        }
    }

    // MARK: MySQL and MariaDB

    /// https://dev.mysql.com/doc/refman/8.4/en/set-variable.html
    private func mySQLSet() -> [SessionStateTracker.Effect] {
        switch word(at: 1) {
        // A setting of the account, of one statement or of the next
        // transaction.
        case "PASSWORD", "DEFAULT", "RESOURCE", "STATEMENT", "TRANSACTION": return []
        case "ROLE": return [change("role", isReset: word(at: 2) == "DEFAULT")]
        case "GLOBAL" where word(at: 2) == "TRANSACTION": return []
        case "SESSION" where word(at: 2) == "TRANSACTION", "LOCAL" where word(at: 2) == "TRANSACTION":
            return transactionModes(from: 3)
        default: break
        }
        var found: [SessionStateTracker.Effect] = []
        var start = 1
        while start < tokens.count {
            var end = start
            while end < tokens.count, !isComma(end) { end += 1 }
            if let assignment = mySQLAssignment(from: start, to: end) { found.append(assignment) }
            start = end + 1
        }
        return found
    }

    /// The assignment in `start..<end`, nil for one that is not the
    /// session's. One without a scope counts as the session's also after a
    /// GLOBAL one: naming a setting too many does no harm.
    private func mySQLAssignment(from start: Int, to end: Int) -> SessionStateTracker.Effect? {
        guard start < end else { return nil }
        if let variable = userVariable(at: start) {
            return variable.name.hasPrefix(Self.keptOnMySQL) ? .keepsSetting(in: variable.name) : .namesSetting(variable.name)
        }
        let isReset = word(at: end - 1) == "DEFAULT"
        var next = start
        // `SESSION x` and `@@SESSION.x`.
        switch word(at: start) {
        case "GLOBAL", "PERSIST", "PERSIST_ONLY", "@@GLOBAL", "@@PERSIST", "@@PERSIST_ONLY": return nil
        case "SESSION", "LOCAL": next += 1
        case "@@SESSION", "@@LOCAL": next += 2
        case "NAMES": return change(Self.characterSet, isReset: isReset)
        case "CHARACTER", "CHARSET": return change("character set", isReset: isReset)
        default: break
        }
        guard let written = name(at: next)?.lowercased() else { return nil }
        let setting = written.hasPrefix("@@") ? String(written.dropFirst(2)) : written
        let value = tokens[end - 1].text(in: statement)
        if value.hasPrefix(Self.keptOnMySQL) { return .putsBackSetting(setting, from: value) }
        if setting == "autocommit" {
            return change(setting, isReset: ["1", "ON", "TRUE", "DEFAULT"].contains(value.uppercased()))
        }
        return change(setting, isReset: isReset)
    }

    /// The user variable at `index`, with its `@`, and the index after it.
    private func userVariable(at index: Int) -> (name: String, end: Int)? {
        guard tokens.indices.contains(index) else { return nil }
        if isPunctuation("@", at: index) {
            // @`a name`, @'a name'
            guard let quoted = name(at: index + 1) else { return nil }
            return ("@" + quoted, index + 2)
        }
        let written = tokens[index].text(in: statement)
        guard tokens[index].kind == .word, written.hasPrefix("@"), !written.hasPrefix("@@") else { return nil }
        return (written, index + 1)
    }

    // MARK: Calls

    /// What a function of the server leaves on the session.
    private func calls(driver: DriverID?) -> [SessionStateTracker.Effect] {
        driver == .mysql ? mySQLCalls() : postgresCalls()
    }

    private func postgresCalls() -> [SessionStateTracker.Effect] {
        var found: [SessionStateTracker.Effect] = []
        for (index, word) in words.enumerated() {
            guard let word else { continue }
            if word == "SET_CONFIG" {
                if let effect = configEffect(at: index) { found.append(effect) }
            } else if word.hasPrefix("PG_ADVISORY_LOCK") || word.hasPrefix("PG_TRY_ADVISORY_LOCK") {
                // The other advisory locks end with their transaction.
                found.append(.holdsUnnamedState)
            }
        }
        return found
    }

    private func mySQLCalls() -> [SessionStateTracker.Effect] {
        var found: [SessionStateTracker.Effect] = []
        for index in tokens.indices {
            if word(at: index) == "GET_LOCK" { found.append(.holdsUnnamedState) }
            // SELECT @a := 1.
            if let variable = userVariable(at: index), isPunctuation(":", at: variable.end),
               isPunctuation("=", at: variable.end + 1) {
                found.append(.namesSetting(variable.name))
            }
            // SELECT ... INTO @a, @b.
            guard word(at: index) == "INTO" else { continue }
            var next = index + 1
            while let variable = userVariable(at: next) {
                found.append(.namesSetting(variable.name))
                guard isPunctuation(",", at: variable.end) else { break }
                next = variable.end + 1
            }
        }
        return found
    }

    /// What `set_config('name', value, is_local)` changes, nil when it ends
    /// with its transaction or the name is not written out.
    private func configEffect(at index: Int) -> SessionStateTracker.Effect? {
        guard isPunctuation("(", at: index + 1), let name = string(at: index + 2)?.lowercased() else { return nil }
        let depth = tokens[index + 1].depth
        var end = index + 3
        var source: String?
        while end < tokens.count, !(isPunctuation(")", at: end) && tokens[end].depth == depth) {
            if let value = string(at: end), value.hasPrefix(Self.keptOnPostgres) { source = value }
            end += 1
        }
        if word(at: end - 1) == "TRUE" { return nil }
        if name.hasPrefix(Self.keptOnPostgres) { return .keepsSetting(in: name) }
        if let source { return .putsBackSetting(name, from: source) }
        return .namesSetting(name)
    }

    // MARK: Parts

    /// READ ONLY and ISOLATION LEVEL, for every later transaction.
    private func transactionModes(from start: Int) -> [SessionStateTracker.Effect] {
        var found: [SessionStateTracker.Effect] = []
        for index in tokens.indices.dropFirst(start) {
            switch (word(at: index), word(at: index + 1)) {
            case ("READ", "ONLY"): found.append(.namesSetting(Self.readOnly))
            case ("READ", "WRITE"): found.append(.forgetsSetting(Self.readOnly))
            case ("ISOLATION", "LEVEL"): found.append(.namesSetting(Self.isolationLevel))
            default: break
            }
        }
        return found
    }

    private func change(_ name: String, isReset: Bool) -> SessionStateTracker.Effect {
        isReset ? .forgetsSetting(name) : .namesSetting(name)
    }

    private func isComma(_ index: Int) -> Bool { isPunctuation(",", at: index) && tokens[index].depth == 0 }

    private func isPunctuation(_ mark: Unicode.Scalar, at index: Int) -> Bool {
        tokens.indices.contains(index) && tokens[index].kind == .punctuation(mark)
    }

    private func word(at index: Int) -> String? {
        words.indices.contains(index) ? words[index] : nil
    }

    /// A name without its quotes, in its own case.
    private func name(at index: Int) -> String? {
        guard tokens.indices.contains(index) else { return nil }
        switch tokens[index].kind {
        case .word: return tokens[index].text(in: statement)
        case .quotedIdentifier, .string: return String(tokens[index].text(in: statement).dropFirst().dropLast())
        default: return nil
        }
    }

    private func string(at index: Int) -> String? {
        guard tokens.indices.contains(index), tokens[index].kind == .string else { return nil }
        return name(at: index)
    }

    /// A name such as `app.tenant`, and the index after it.
    private func dottedName(at index: Int) -> (name: String, end: Int)? {
        guard var whole = name(at: index) else { return nil }
        var end = index + 1
        while isPunctuation(".", at: end), let part = name(at: end + 1) {
            whole += "." + part
            end += 2
        }
        return (whole, end)
    }
}
